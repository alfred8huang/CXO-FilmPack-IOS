package dev.cxo.filmpack.core

/** Random-access read-only bytes (a file on iOS); keeps the 124 MB grain pack out of memory. */
interface ByteSource {
    val size: Long
    fun read(offset: Long, length: Int): ByteArray
    /** Direct little-endian RGB16 read into caller-owned scratch. */
    fun readShorts(offset: Long, target: ShortArray, count: Int) {
        require(count in 0..target.size)
        val bytes = read(offset, count * 2)
        for (i in 0 until count) target[i] = ((bytes[2*i].toInt() and 255) or (bytes[2*i+1].toInt() shl 8)).toShort()
    }
    fun close()
}

/** zlib `uncompress` of a whole buffer into at most [maxSize] bytes; platform-provided. */
expect fun zlibInflate(source: ByteArray, maxSize: Int): ByteArray

/** Opens a regular file as a [ByteSource]; platform-provided. */
expect fun openFileSource(path: String): ByteSource
