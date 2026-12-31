package com.socialgoogol.sgreader

import android.util.Base64
import org.w3c.dom.Element
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import javax.crypto.Cipher
import javax.crypto.spec.IvParameterSpec
import javax.crypto.spec.SecretKeySpec
import javax.xml.parsers.DocumentBuilderFactory
import kotlin.math.min

class InvalidOfficePasswordException(message: String = "Incorrect password. Please try again.") : Exception(message)
class UnsupportedOfficeEncryptionException(message: String) : Exception(message)

/**
 * Self-contained ECMA-376 OLE2 Compound Binary + Standard & Agile Encryption decryptor.
 * Uses only Android JDK 17 standard cryptography (zero external dependencies, 100% offline).
 */
object OfficeDecryptor {
    private val OLE2_MAGIC = byteArrayOf(
        0xD0.toByte(), 0xCF.toByte(), 0x11.toByte(), 0xE0.toByte(),
        0xA1.toByte(), 0xB1.toByte(), 0x1A.toByte(), 0xE1.toByte()
    )

    private val BLOCK_KEY_VERIFIER_HASH_INPUT = byteArrayOf(
        0xfe.toByte(), 0xa7.toByte(), 0xd2.toByte(), 0x76.toByte(),
        0x3b.toByte(), 0x4b.toByte(), 0x9e.toByte(), 0x79.toByte()
    )
    private val BLOCK_KEY_VERIFIER_HASH_VALUE = byteArrayOf(
        0xd7.toByte(), 0xaa.toByte(), 0x0f.toByte(), 0x6d.toByte(),
        0x30.toByte(), 0x61.toByte(), 0x34.toByte(), 0x4e.toByte()
    )
    private val BLOCK_KEY_ENCRYPTED_KEY_VALUE = byteArrayOf(
        0x14.toByte(), 0x6e.toByte(), 0x0b.toByte(), 0xe7.toByte(),
        0xab.toByte(), 0xac.toByte(), 0xd0.toByte(), 0xd6.toByte()
    )

    private const val END_OF_CHAIN = 0xFFFFFFFE.toInt()
    private const val FREE_SECT = 0xFFFFFFFF.toInt()
    private const val MINI_STREAM_CUTOFF = 4096

    fun decryptFile(filePath: String, password: String): ByteArray {
        val file = File(filePath)
        if (!file.exists()) {
            throw IllegalArgumentException("Document file does not exist.")
        }
        val bytes = file.readBytes()
        return decryptBytes(bytes, password)
    }

    fun decryptBytes(bytes: ByteArray, password: String): ByteArray {
        if (!isOle2(bytes)) {
            throw UnsupportedOfficeEncryptionException("File is not an encrypted OLE2 Office document.")
        }

        val cfb = Ole2Container(bytes)
        val encryptionInfo = cfb.readStream("EncryptionInfo")
            ?: throw UnsupportedOfficeEncryptionException("Legacy binary Office 97-2003 format or missing EncryptionInfo stream.")
        val encryptedPackage = cfb.readStream("EncryptedPackage")
            ?: throw UnsupportedOfficeEncryptionException("Missing EncryptedPackage stream in encrypted document.")

        if (encryptionInfo.size < 8) {
            throw UnsupportedOfficeEncryptionException("Corrupted EncryptionInfo header.")
        }

        val headerBuf = ByteBuffer.wrap(encryptionInfo).order(ByteOrder.LITTLE_ENDIAN)
        val versionMajor = headerBuf.short.toInt() and 0xFFFF
        val versionMinor = headerBuf.short.toInt() and 0xFFFF
        // flags at offset 4 (4 bytes)

        val decrypted = when {
            versionMajor == 4 && versionMinor == 4 ->
                decryptAgile(encryptionInfo, encryptedPackage, password)
            (versionMajor == 2 || versionMajor == 3 || versionMajor == 4) && versionMinor == 2 ->
                decryptStandard(encryptionInfo, encryptedPackage, password)
            else ->
                throw UnsupportedOfficeEncryptionException("Unsupported Office encryption version ($versionMajor.$versionMinor).")
        }

        if (decrypted.size < 4 || decrypted[0] != 0x50.toByte() || decrypted[1] != 0x4B.toByte()) {
            throw InvalidOfficePasswordException("Password verification succeeded, but decrypted payload is not a valid Office document.")
        }

        return decrypted
    }

    private fun isOle2(bytes: ByteArray): Boolean {
        if (bytes.size < OLE2_MAGIC.size) return false
        for (i in OLE2_MAGIC.indices) {
            if (bytes[i] != OLE2_MAGIC[i]) return false
        }
        return true
    }

    // =========================================================================
    // ECMA-376 Agile Encryption (Office 2010 / 2013 / 2016 / 2019 / 2021 / 365)
    // =========================================================================
    private fun decryptAgile(
        encryptionInfo: ByteArray,
        encryptedPackage: ByteArray,
        password: String
    ): ByteArray {
        val xmlBytes = encryptionInfo.copyOfRange(8, encryptionInfo.size)
        val dbf = DocumentBuilderFactory.newInstance().apply {
            isNamespaceAware = true
            try {
                setFeature("http://apache.org/xml/features/disallow-doctype-decl", true)
                setFeature("http://xml.org/sax/features/external-general-entities", false)
                setFeature("http://xml.org/sax/features/external-parameter-entities", false)
            } catch (_: Exception) {}
        }
        val doc = dbf.newDocumentBuilder().parse(ByteArrayInputStream(xmlBytes))

        val keyDataNode = findFirstElementByLocalName(doc.documentElement, "keyData")
            ?: throw UnsupportedOfficeEncryptionException("Missing keyData element in Agile EncryptionInfo.")
        val pwEncryptorNode = findFirstElementByLocalName(doc.documentElement, "encryptedKey")
            ?: throw UnsupportedOfficeEncryptionException("Missing password encryptedKey element in Agile EncryptionInfo.")

        // KeyData attributes (for EncryptedPackage segments)
        val kdSalt = Base64.decode(keyDataNode.getAttribute("saltValue"), Base64.DEFAULT)
        val kdBlockSize = keyDataNode.getAttribute("blockSize").toIntOrNull() ?: 16
        val kdHashAlg = mapHashAlgorithm(keyDataNode.getAttribute("hashAlgorithm"))
        val kdCipherAlg = keyDataNode.getAttribute("cipherAlgorithm")
        val kdChaining = keyDataNode.getAttribute("cipherChaining")

        // PasswordKeyEncryptor attributes (for secret key recovery & verification)
        val spinCount = pwEncryptorNode.getAttribute("spinCount").toIntOrNull() ?: 100000
        if (spinCount < 0 || spinCount > 5_000_000) {
            throw UnsupportedOfficeEncryptionException("Invalid spinCount in Agile encryption header: $spinCount")
        }
        val pwSalt = Base64.decode(pwEncryptorNode.getAttribute("saltValue"), Base64.DEFAULT)
        val pwBlockSize = pwEncryptorNode.getAttribute("blockSize").toIntOrNull() ?: 16
        val pwKeyBits = pwEncryptorNode.getAttribute("keyBits").toIntOrNull() ?: 256
        val pwKeyBytes = pwKeyBits / 8
        val pwHashAlg = mapHashAlgorithm(pwEncryptorNode.getAttribute("hashAlgorithm"))
        val pwCipherAlg = pwEncryptorNode.getAttribute("cipherAlgorithm")
        val pwChaining = pwEncryptorNode.getAttribute("cipherChaining")

        if (!pwCipherAlg.equals("AES", ignoreCase = true) || !kdCipherAlg.equals("AES", ignoreCase = true)) {
            throw UnsupportedOfficeEncryptionException("Unsupported Agile cipher algorithm ($pwCipherAlg / $kdCipherAlg).")
        }

        val encVerifierHashInput = Base64.decode(pwEncryptorNode.getAttribute("encryptedVerifierHashInput"), Base64.DEFAULT)
        val encVerifierHashValue = Base64.decode(pwEncryptorNode.getAttribute("encryptedVerifierHashValue"), Base64.DEFAULT)
        val encKeyValue = Base64.decode(pwEncryptorNode.getAttribute("encryptedKeyValue"), Base64.DEFAULT)

        // 1. Iterated password hash H_n
        val md = MessageDigest.getInstance(pwHashAlg)
        val pwBytes = password.toByteArray(StandardCharsets.UTF_16LE)
        md.update(pwSalt)
        md.update(pwBytes)
        var h = md.digest()

        val iterBytes = ByteArray(4)
        for (i in 0 until spinCount) {
            putLe32(iterBytes, i)
            md.reset()
            md.update(iterBytes)
            md.update(h)
            h = md.digest()
        }

        // 2. Verify password
        val pwIv = generateBlockBytes(pwSalt, pwBlockSize, 0x36.toByte())
        val pwTransform = mapCipherTransformation(pwChaining)

        val keyInput = deriveAgileKey(h, BLOCK_KEY_VERIFIER_HASH_INPUT, pwKeyBytes, pwHashAlg)
        val decInput = aesCrypt(keyInput, pwIv, encVerifierHashInput, pwTransform)

        val keyValueCheck = deriveAgileKey(h, BLOCK_KEY_VERIFIER_HASH_VALUE, pwKeyBytes, pwHashAlg)
        val decHashValue = aesCrypt(keyValueCheck, pwIv, encVerifierHashValue, pwTransform)

        md.reset()
        val computedHash = md.digest(decInput)
        val compareLen = min(computedHash.size, decHashValue.size)
        if (compareLen == 0) {
            throw InvalidOfficePasswordException()
        }
        var mismatch = false
        for (i in 0 until compareLen) {
            if (computedHash[i] != decHashValue[i]) {
                mismatch = true
                break
            }
        }
        if (mismatch) {
            throw InvalidOfficePasswordException()
        }

        // 3. Decrypt document secret key
        val keyForSecret = deriveAgileKey(h, BLOCK_KEY_ENCRYPTED_KEY_VALUE, pwKeyBytes, pwHashAlg)
        val rawSecretKey = aesCrypt(keyForSecret, pwIv, encKeyValue, pwTransform)
        val secretKey = rawSecretKey.copyOf(min(rawSecretKey.size, pwKeyBytes))

        // 4. Decrypt EncryptedPackage in 4096-byte segments
        return decryptSegmentedPackage(
            encryptedPackage = encryptedPackage,
            secretKey = secretKey,
            kdSalt = kdSalt,
            kdBlockSize = kdBlockSize,
            kdHashAlg = kdHashAlg,
            kdChaining = kdChaining
        )
    }

    private fun decryptSegmentedPackage(
        encryptedPackage: ByteArray,
        secretKey: ByteArray,
        kdSalt: ByteArray,
        kdBlockSize: Int,
        kdHashAlg: String,
        kdChaining: String
    ): ByteArray {
        if (encryptedPackage.size < 8) {
            throw UnsupportedOfficeEncryptionException("EncryptedPackage stream is too short.")
        }
        val originalSize = ByteBuffer.wrap(encryptedPackage, 0, 8).order(ByteOrder.LITTLE_ENDIAN).long
        if (originalSize < 0 || originalSize > encryptedPackage.size.toLong()) {
            throw UnsupportedOfficeEncryptionException("Invalid decrypted package size header.")
        }

        val transform = mapCipherTransformation(kdChaining)
        val md = MessageDigest.getInstance(kdHashAlg)
        val segBytes = ByteArray(4)
        val output = ByteArrayOutputStream(originalSize.toInt())

        val segmentSize = 4096
        var offset = 8
        var segIndex = 0
        while (offset < encryptedPackage.size) {
            val end = min(offset + segmentSize, encryptedPackage.size)
            val chunk = encryptedPackage.copyOfRange(offset, end)

            putLe32(segBytes, segIndex)
            md.reset()
            md.update(kdSalt)
            md.update(segBytes)
            val iv = generateBlockBytes(md.digest(), kdBlockSize, 0x36.toByte())

            val decryptedChunk = aesCrypt(secretKey, iv, chunk, transform)
            output.write(decryptedChunk)

            offset = end
            segIndex++
        }

        val full = output.toByteArray()
        return full.copyOf(min(full.size, originalSize.toInt()))
    }

    // =========================================================================
    // ECMA-376 Standard Encryption (Office 2007 AES-128 / AES-192 / AES-256 ECB)
    // =========================================================================
    private fun decryptStandard(
        encryptionInfo: ByteArray,
        encryptedPackage: ByteArray,
        password: String
    ): ByteArray {
        val buf = ByteBuffer.wrap(encryptionInfo).order(ByteOrder.LITTLE_ENDIAN)
        buf.position(8)
        val headerSize = buf.int
        if (headerSize < 24 || 12 + headerSize > encryptionInfo.size) {
            throw UnsupportedOfficeEncryptionException("Invalid Standard EncryptionHeader size.")
        }

        val headerStart = 12
        buf.position(headerStart)
        /* flags */ buf.int
        /* sizeExtra */ buf.int
        val algId = buf.int
        val algIdHash = buf.int
        val keySizeBits = buf.int
        /* providerType */ buf.int
        /* reserved1 */ buf.int
        /* reserved2 */ buf.int

        // Check AES algorithm IDs: 0x0000660E (AES-128), 0x0000660F (AES-192), 0x00006610 (AES-256)
        val isAes = algId == 0 || algId == 0x0000660E || algId == 0x0000660F || algId == 0x00006610
        if (!isAes) {
            throw UnsupportedOfficeEncryptionException("Unsupported Standard encryption cipher (algId=0x${algId.toString(16)}).")
        }
        val effectiveKeyBits = when {
            keySizeBits == 128 || keySizeBits == 192 || keySizeBits == 256 -> keySizeBits
            algId == 0x0000660F -> 192
            algId == 0x00006610 -> 256
            else -> 128
        }
        val keyBytes = effectiveKeyBits / 8

        val hashAlg = if (algIdHash == 0 || algIdHash == 0x00008004) "SHA-1"
        else throw UnsupportedOfficeEncryptionException("Unsupported Standard hash algorithm (algIdHash=0x${algIdHash.toString(16)}).")

        val verifierStart = headerStart + headerSize
        if (verifierStart + 4 > encryptionInfo.size) {
            throw UnsupportedOfficeEncryptionException("Missing Standard EncryptionVerifier.")
        }
        buf.position(verifierStart)
        val saltSize = buf.int
        if (saltSize <= 0 || verifierStart + 4 + saltSize + 16 + 4 > encryptionInfo.size) {
            throw UnsupportedOfficeEncryptionException("Invalid Standard EncryptionVerifier structure.")
        }

        val salt = ByteArray(saltSize)
        buf.get(salt)
        val encryptedVerifier = ByteArray(16)
        buf.get(encryptedVerifier)
        val verifierHashSize = buf.int
        val remaining = encryptionInfo.size - buf.position()
        val encHashLen = if (remaining >= 32) 32 else remaining
        val encryptedVerifierHash = ByteArray(encHashLen)
        buf.get(encryptedVerifierHash)

        // Key derivation per [MS-OFFCRYPTO] 2.3.4.7
        val md = MessageDigest.getInstance(hashAlg)
        val pwBytes = password.toByteArray(StandardCharsets.UTF_16LE)
        md.update(salt)
        md.update(pwBytes)
        var h = md.digest()

        val iterBytes = ByteArray(4)
        for (i in 0 until 50000) {
            putLe32(iterBytes, i)
            md.reset()
            md.update(iterBytes)
            md.update(h)
            h = md.digest()
        }
        putLe32(iterBytes, 0)
        md.reset()
        md.update(h)
        md.update(iterBytes)
        val hFinal = md.digest()

        // Derive X1 and X2
        val x1 = deriveStandardBlock(md, hFinal, 0x36.toByte())
        val x2 = deriveStandardBlock(md, hFinal, 0x5C.toByte())
        val x3 = x1 + x2
        val secretKey = x3.copyOf(keyBytes)

        // Verify password using AES/ECB/NoPadding
        val cipher = Cipher.getInstance("AES/ECB/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(secretKey, "AES"))
        val decVerifier = cipher.doFinal(encryptedVerifier)
        val decVerifierHash = cipher.doFinal(encryptedVerifierHash)

        md.reset()
        val computedHash = md.digest(decVerifier)
        val checkLen = min(min(computedHash.size, verifierHashSize), decVerifierHash.size)
        if (checkLen <= 0) {
            throw InvalidOfficePasswordException()
        }
        for (i in 0 until checkLen) {
            if (computedHash[i] != decVerifierHash[i]) {
                throw InvalidOfficePasswordException()
            }
        }

        // Decrypt EncryptedPackage
        if (encryptedPackage.size < 8) {
            throw UnsupportedOfficeEncryptionException("EncryptedPackage stream is too short.")
        }
        val originalSize = ByteBuffer.wrap(encryptedPackage, 0, 8).order(ByteOrder.LITTLE_ENDIAN).long
        if (originalSize < 0 || originalSize > encryptedPackage.size.toLong()) {
            throw UnsupportedOfficeEncryptionException("Invalid decrypted package size header.")
        }
        val encPayload = encryptedPackage.copyOfRange(8, encryptedPackage.size)
        val decPayload = cipher.doFinal(encPayload)
        return decPayload.copyOf(min(decPayload.size, originalSize.toInt()))
    }

    private fun deriveStandardBlock(md: MessageDigest, hFinal: ByteArray, padByte: Byte): ByteArray {
        val buf = ByteArray(64) { padByte }
        for (i in 0 until min(hFinal.size, 64)) {
            buf[i] = (buf[i].toInt() xor hFinal[i].toInt()).toByte()
        }
        md.reset()
        return md.digest(buf)
    }

    private fun deriveAgileKey(
        hIterated: ByteArray,
        blockKey: ByteArray,
        keyBytes: Int,
        hashAlg: String
    ): ByteArray {
        val md = MessageDigest.getInstance(hashAlg)
        md.update(hIterated)
        md.update(blockKey)
        return generateBlockBytes(md.digest(), keyBytes, 0x36.toByte())
    }

    private fun generateBlockBytes(input: ByteArray, targetSize: Int, padByte: Byte): ByteArray {
        val out = ByteArray(targetSize) { padByte }
        System.arraycopy(input, 0, out, 0, min(input.size, targetSize))
        return out
    }

    private fun aesCrypt(key: ByteArray, iv: ByteArray, data: ByteArray, transformation: String): ByteArray {
        val cipher = Cipher.getInstance(transformation)
        cipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), IvParameterSpec(iv))
        return cipher.doFinal(data)
    }

    private fun mapHashAlgorithm(name: String): String = when (name.uppercase()) {
        "SHA1", "SHA-1" -> "SHA-1"
        "SHA256", "SHA-256" -> "SHA-256"
        "SHA384", "SHA-384" -> "SHA-384"
        "SHA512", "SHA-512" -> "SHA-512"
        else -> throw UnsupportedOfficeEncryptionException("Unsupported hash algorithm: $name")
    }

    private fun mapCipherTransformation(chaining: String): String = when (chaining) {
        "ChainingModeCBC", "" -> "AES/CBC/NoPadding"
        "ChainingModeCFB" -> "AES/CFB/NoPadding"
        else -> throw UnsupportedOfficeEncryptionException("Unsupported cipher chaining mode: $chaining")
    }

    private fun putLe32(target: ByteArray, value: Int) {
        target[0] = (value and 0xFF).toByte()
        target[1] = ((value ushr 8) and 0xFF).toByte()
        target[2] = ((value ushr 16) and 0xFF).toByte()
        target[3] = ((value ushr 24) and 0xFF).toByte()
    }

    private fun findFirstElementByLocalName(root: Element, localName: String): Element? {
        if (root.localName == localName || root.tagName.endsWith(":$localName") || root.tagName == localName) {
            return root
        }
        val children = root.childNodes
        for (i in 0 until children.length) {
            val node = children.item(i)
            if (node is Element) {
                val found = findFirstElementByLocalName(node, localName)
                if (found != null) return found
            }
        }
        return null
    }

    // =========================================================================
    // Minimal OLE2 Compound Binary File (CFB) Stream Reader
    // =========================================================================
    private class Ole2Container(private val bytes: ByteArray) {
        private val bd = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
        private val sectorSize: Int
        private val miniSectorSize: Int
        private val fat: IntArray
        private val miniFat: IntArray
        private val entries: List<DirEntry>
        private val miniStream: ByteArray

        data class DirEntry(
            val name: String,
            val objectType: Int,
            val startSector: Int,
            val size: Long
        )

        init {
            val sectorShift = bd.getShort(0x1E).toInt() and 0xFFFF
            val miniSectorShift = bd.getShort(0x20).toInt() and 0xFFFF
            if (sectorShift < 7 || sectorShift > 16) {
                throw UnsupportedOfficeEncryptionException("Invalid OLE2 sector shift: $sectorShift")
            }
            sectorSize = 1 shl sectorShift
            miniSectorSize = 1 shl miniSectorShift

            val numFatSectors = bd.getInt(0x2C)
            val firstDirSector = bd.getInt(0x30)
            val firstMiniFatSector = bd.getInt(0x3C)
            val numMiniFatSectors = bd.getInt(0x40)
            val firstDifatSector = bd.getInt(0x44)
            val numDifatSectors = bd.getInt(0x48)

            // Collect FAT sector IDs from header DIFAT (109 entries) + DIFAT chain
            val fatSectorIds = ArrayList<Int>(numFatSectors)
            for (i in 0 until 109) {
                if (fatSectorIds.size >= numFatSectors) break
                val sid = bd.getInt(0x4C + i * 4)
                if (sid != FREE_SECT && sid != END_OF_CHAIN && sid >= 0) {
                    fatSectorIds.add(sid)
                }
            }
            var difatSid = firstDifatSector
            var difatSeen = 0
            while (difatSid != END_OF_CHAIN && difatSid != FREE_SECT && difatSeen < numDifatSectors && fatSectorIds.size < numFatSectors) {
                val off = sectorOffset(difatSid)
                if (off + sectorSize > bytes.size) break
                val count = (sectorSize / 4) - 1
                for (i in 0 until count) {
                    if (fatSectorIds.size >= numFatSectors) break
                    val sid = bd.getInt(off + i * 4)
                    if (sid != FREE_SECT && sid != END_OF_CHAIN && sid >= 0) {
                        fatSectorIds.add(sid)
                    }
                }
                difatSid = bd.getInt(off + count * 4)
                difatSeen++
            }

            // Build FAT table
            val fatList = ArrayList<Int>(fatSectorIds.size * (sectorSize / 4))
            for (fsid in fatSectorIds) {
                val off = sectorOffset(fsid)
                if (off + sectorSize > bytes.size) continue
                for (i in 0 until (sectorSize / 4)) {
                    fatList.add(bd.getInt(off + i * 4))
                }
            }
            fat = fatList.toIntArray()

            // Parse directory entries
            val dirBytes = readFatChain(firstDirSector, -1L)
            val dirBuf = ByteBuffer.wrap(dirBytes).order(ByteOrder.LITTLE_ENDIAN)
            val parsedEntries = mutableListOf<DirEntry>()
            val numEntries = dirBytes.size / 128
            for (i in 0 until numEntries) {
                val eOff = i * 128
                val nameLen = dirBuf.getShort(eOff + 0x40).toInt() and 0xFFFF
                val objType = dirBytes[eOff + 0x42].toInt() and 0xFF
                val startSector = dirBuf.getInt(eOff + 0x74)
                val sizeLow = dirBuf.getInt(eOff + 0x78).toLong() and 0xFFFFFFFFL
                val sizeHigh = if (sectorShift == 9) 0L else (dirBuf.getInt(eOff + 0x7C).toLong() and 0xFFFFFFFFL)
                val size = (sizeHigh shl 32) or sizeLow

                if (objType == 0 || nameLen < 2 || nameLen > 64) continue
                val name = String(dirBytes, eOff, nameLen - 2, StandardCharsets.UTF_16LE)
                parsedEntries.add(DirEntry(name, objType, startSector, size))
            }
            entries = parsedEntries

            // Build mini-FAT
            val miniFatBytes = if (firstMiniFatSector != END_OF_CHAIN && firstMiniFatSector != FREE_SECT && numMiniFatSectors > 0) {
                readFatChain(firstMiniFatSector, (numMiniFatSectors.toLong() * sectorSize))
            } else {
                ByteArray(0)
            }
            val miniFatBuf = ByteBuffer.wrap(miniFatBytes).order(ByteOrder.LITTLE_ENDIAN)
            miniFat = IntArray(miniFatBytes.size / 4) { miniFatBuf.getInt(it * 4) }

            // Root entry holds the mini-stream
            val root = entries.firstOrNull { it.objectType == 5 }
            miniStream = if (root != null && root.size > 0 && root.startSector != END_OF_CHAIN && root.startSector != FREE_SECT) {
                readFatChain(root.startSector, root.size)
            } else {
                ByteArray(0)
            }
        }

        fun readStream(name: String): ByteArray? {
            val entry = entries.firstOrNull { it.objectType == 2 && it.name.equals(name, ignoreCase = true) }
                ?: return null
            if (entry.size == 0L) return ByteArray(0)
            return if (entry.size < MINI_STREAM_CUTOFF && miniStream.isNotEmpty()) {
                readMiniChain(entry.startSector, entry.size)
            } else {
                readFatChain(entry.startSector, entry.size)
            }
        }

        private fun sectorOffset(sid: Int): Int = 512 + sid * sectorSize

        private fun readFatChain(startSector: Int, expectedSize: Long): ByteArray {
            val out = ByteArrayOutputStream()
            val visited = HashSet<Int>()
            var sid = startSector
            while (sid != END_OF_CHAIN && sid != FREE_SECT && sid >= 0 && visited.add(sid)) {
                val off = sectorOffset(sid)
                if (off < 0 || off >= bytes.size) break
                val len = min(sectorSize, bytes.size - off)
                out.write(bytes, off, len)
                if (expectedSize >= 0 && out.size().toLong() >= expectedSize) break
                if (sid >= fat.size) break
                sid = fat[sid]
            }
            val raw = out.toByteArray()
            return if (expectedSize >= 0 && raw.size.toLong() > expectedSize) {
                raw.copyOf(expectedSize.toInt())
            } else {
                raw
            }
        }

        private fun readMiniChain(startMiniSector: Int, expectedSize: Long): ByteArray {
            val out = ByteArrayOutputStream()
            val visited = HashSet<Int>()
            var sid = startMiniSector
            while (sid != END_OF_CHAIN && sid != FREE_SECT && sid >= 0 && visited.add(sid)) {
                val off = sid * miniSectorSize
                if (off < 0 || off >= miniStream.size) break
                val len = min(miniSectorSize, miniStream.size - off)
                out.write(miniStream, off, len)
                if (expectedSize >= 0 && out.size().toLong() >= expectedSize) break
                if (sid >= miniFat.size) break
                sid = miniFat[sid]
            }
            val raw = out.toByteArray()
            return if (expectedSize >= 0 && raw.size.toLong() > expectedSize) {
                raw.copyOf(expectedSize.toInt())
            } else {
                raw
            }
        }
    }
}
