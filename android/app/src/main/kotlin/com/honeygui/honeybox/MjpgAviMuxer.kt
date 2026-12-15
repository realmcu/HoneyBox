package com.honeygui.honeybox

import android.graphics.ImageFormat
import android.graphics.Rect
import android.graphics.YuvImage
import java.io.ByteArrayOutputStream

/**
 * Muxes JPEG frames into an AVI(MJPG) container — the format the design tool
 * (`tools/video-converter-ts`) produces with
 * `ffmpeg -vcodec mjpeg -pix_fmt yuvj420p -q:v <n>`.
 *
 * Two things here are not obvious and both come from that tool:
 *
 *  · **Frames are baseline JPEG in YUV420**. The encoder goes through
 *    `YuvImage.compressToJpeg`, which is libjpeg with 4:2:0 subsampling — the
 *    same yuvj420p the ffmpeg command line produces. `Bitmap.compress` is NOT
 *    used: at quality 100 it can emit 4:4:4, which the device decoder rejects.
 *
 *  · **Every frame's data must start on an 8-byte boundary** (the tool's
 *    `AviAligner` post-process). The first frame is aligned by construction
 *    (this header is 232 bytes, see [FIRST_FRAME_DATA_OFFSET]); later frames are
 *    aligned by padding the *previous* JPEG through an APP1 segment, so that
 *    `8 (chunk header) + len (+ word pad)` is a multiple of 8. Padding goes into
 *    APP1 rather than into the chunk because the device parses the JPEG in
 *    place — trailing zeros outside the JPEG would be a decode error.
 */
internal object MjpgAviMuxer {

    private const val AVIH_BODY = 56
    private const val STRH_BODY = 56
    private const val STRF_BODY = 40

    private const val AVIH_CHUNK = 8 + AVIH_BODY            // 64
    private const val STRH_CHUNK = 8 + STRH_BODY            // 64
    private const val STRF_CHUNK = 8 + STRF_BODY            // 48
    private const val STRL_PAYLOAD = 4 + STRH_CHUNK + STRF_CHUNK   // 116
    private const val STRL_CHUNK = 8 + STRL_PAYLOAD         // 124
    private const val HDRL_PAYLOAD = 4 + AVIH_CHUNK + STRL_CHUNK   // 192
    private const val HDRL_CHUNK = 8 + HDRL_PAYLOAD         // 200

    /** RIFF(12) + hdrl(200) + LIST(8) + 'movi'(4) + 首帧块头(8)。 */
    private const val FIRST_FRAME_DATA_OFFSET = 12 + HDRL_CHUNK + 8 + 4 + 8  // 232

    /**
     * @param frames one JPEG per frame, already YUV420 baseline.
     * @return complete AVI(MJPG) bytes, frames 8-byte aligned.
     */
    fun buildAvi(frames: List<ByteArray>, width: Int, height: Int, fps: Int): ByteArray {
        require(frames.isNotEmpty()) { "no frames" }
        val n = frames.size
        val safeFps = if (fps > 0) fps else 10
        val usecPerFrame = Math.round(1_000_000.0 / safeFps).toInt()

        // 对齐：除最后一帧外，每帧补 APP1，使「块头 + 数据(+字填充)」是 8 的倍数。
        val padded = ArrayList<ByteArray>(n)
        var maxFrameLen = 0
        for (i in 0 until n) {
            var f = frames[i]
            if (i < n - 1) f = alignJpeg(f)
            padded.add(f)
            if (f.size > maxFrameLen) maxFrameLen = f.size
        }

        var moviPayload = 4 // "movi"
        var framesBytes = 0
        for (f in padded) {
            moviPayload += 8 + f.size + (f.size and 1)
            framesBytes += 8 + f.size + (f.size and 1)
        }
        val idx1Payload = n * 16
        // 首帧数据偏移 + 各帧块 + idx1 块。
        val total = FIRST_FRAME_DATA_OFFSET + framesBytes + 8 + idx1Payload

        val out = ByteArray(total)
        var p = 0
        fun u8(v: Int) { out[p++] = (v and 0xFF).toByte() }
        fun u16(v: Int) {
            out[p++] = (v and 0xFF).toByte()
            out[p++] = ((v shr 8) and 0xFF).toByte()
        }
        fun u32(v: Int) {
            out[p++] = (v and 0xFF).toByte()
            out[p++] = ((v shr 8) and 0xFF).toByte()
            out[p++] = ((v shr 16) and 0xFF).toByte()
            out[p++] = ((v shr 24) and 0xFF).toByte()
        }
        fun fourcc(s: String) {
            out[p++] = s[0].code.toByte()
            out[p++] = s[1].code.toByte()
            out[p++] = s[2].code.toByte()
            out[p++] = s[3].code.toByte()
        }

        // ── RIFF ──
        fourcc("RIFF")
        u32(total - 8)
        fourcc("AVI ")

        // ── LIST hdrl ──
        fourcc("LIST")
        u32(HDRL_PAYLOAD)
        fourcc("hdrl")

        // avih (AVIMAINHEADER, 56B)
        fourcc("avih")
        u32(AVIH_BODY)
        u32(usecPerFrame)
        u32(0)                          // max_byte_rate
        u32(0)                          // padding_granularity
        u32(0x10)                       // flags = AVIF_HASINDEX
        u32(n)                          // total_frame
        u32(0)                          // initial_frame
        u32(1)                          // streams
        u32(maxFrameLen)                // buffer_size
        u32(width)
        u32(height)
        u32(0); u32(0); u32(0); u32(0)  // reserved[4]

        // LIST strl
        fourcc("LIST")
        u32(STRL_PAYLOAD)
        fourcc("strl")

        // strh (AVISTREAMHEADER, 56B)
        fourcc("strh")
        u32(STRH_BODY)
        fourcc("vids")
        fourcc("MJPG")
        u32(0)                          // flags
        u32(0)                          // priority + language
        u32(0)                          // initial_frames
        u32(1)                          // scale
        u32(safeFps)                    // rate (rate/scale = fps)
        u32(0)                          // start
        u32(n)                          // length
        u32(maxFrameLen)                // buffer_size
        u32(0xFFFFFFFF.toInt())         // quality = -1 (default)
        u32(0)                          // sample_size
        u16(0); u16(0); u16(width); u16(height)   // rcFrame

        // strf (BITMAPINFOHEADER, 40B)
        fourcc("strf")
        u32(STRF_BODY)
        u32(STRF_BODY)                  // biSize
        u32(width)                      // biWidth
        u32(height)                     // biHeight
        u16(1)                          // biPlanes
        u16(24)                         // biBitCount
        fourcc("MJPG")                  // biCompression
        u32(width * height * 3)         // biSizeImage
        u32(0)                          // biXPelsPerMeter
        u32(0)                          // biYPelsPerMeter
        u32(0)                          // biClrUsed
        u32(0)                          // biClrImportant

        // ── LIST movi ──
        fourcc("LIST")
        u32(moviPayload)
        val moviBeacon = p
        fourcc("movi")

        // 帧数据的对齐全靠这个固定头长：首帧数据必须落在 8 的倍数上，后面的帧
        // 由 APP1 填充接力。头一改，这里立刻炸，而不是产出一个设备解不了的 AVI。
        check(p + 8 == FIRST_FRAME_DATA_OFFSET) {
            "MJPG header drifted: ${p + 8} != $FIRST_FRAME_DATA_OFFSET"
        }

        val frameOffsets = IntArray(n)
        for (i in 0 until n) {
            frameOffsets[i] = p - moviBeacon
            val f = padded[i]
            fourcc("00dc")
            u32(f.size)
            System.arraycopy(f, 0, out, p, f.size)
            p += f.size
            if (f.size and 1 != 0) out[p++] = 0
        }

        // ── idx1 ──
        fourcc("idx1")
        u32(idx1Payload)
        for (i in 0 until n) {
            fourcc("00dc")
            u32(0x10)                   // 每个 JPEG 都是关键帧
            u32(frameOffsets[i])
            u32(padded[i].size)
        }

        return out
    }

    /**
     * 把一帧 JPEG 补到「下一个块的起始地址仍是 8 的倍数」。
     *
     * 需要满足 `(len + (len and 1)) % 8 == 0`：块头固定 8 字节，AVI 还要求数据
     * 长度按字（2 字节）对齐，所以奇数长度会额外占 1 字节填充。
     */
    private fun alignJpeg(jpeg: ByteArray): ByteArray {
        val len = jpeg.size
        val need = (8 - ((len + (len and 1)) % 8)) % 8
        if (need == 0) return jpeg
        return insertApp1Padding(jpeg, need)
    }

    /**
     * 在 SOI（和紧随其后的 APP0）之后插入一个 APP1 段做填充。
     *
     * `YuvImage.compressToJpeg` 的输出以 `FFD8 FFE0` 开头（JFIF APP0），APP1 插在
     * APP0 之后、其余段之前，解码器会直接忽略它。
     */
    private fun insertApp1Padding(jpeg: ByteArray, need: Int): ByteArray {
        if (jpeg.size < 2 || (jpeg[0].toInt() and 0xFF) != 0xFF ||
            (jpeg[1].toInt() and 0xFF) != 0xD8
        ) {
            return jpeg
        }
        var insertAt = 2
        // APP0: FF E0 <len hi><len lo> ...（len 含自身 2 字节）
        if (jpeg.size >= 6 && (jpeg[2].toInt() and 0xFF) == 0xFF &&
            (jpeg[3].toInt() and 0xFF) == 0xE0
        ) {
            val segLen = ((jpeg[4].toInt() and 0xFF) shl 8) or (jpeg[5].toInt() and 0xFF)
            insertAt = 2 + 2 + segLen
        }

        val app1 = ByteArray(4 + 4 + need)
        app1[0] = 0xFF.toByte()
        app1[1] = 0xE1.toByte()
        val segLen = 2 + 4 + need
        app1[2] = ((segLen shr 8) and 0xFF).toByte()
        app1[3] = (segLen and 0xFF).toByte()
        app1[4] = 'E'.code.toByte()
        app1[5] = 'X'.code.toByte()
        app1[6] = 'I'.code.toByte()
        app1[7] = 'F'.code.toByte()

        val out = ByteArray(jpeg.size + app1.size)
        System.arraycopy(jpeg, 0, out, 0, insertAt)
        System.arraycopy(app1, 0, out, insertAt, app1.size)
        System.arraycopy(jpeg, insertAt, out, insertAt + app1.size, jpeg.size - insertAt)
        return out
    }
}

/**
 * RGBA → YUV420 JPEG 编码器（NV21 交到 `YuvImage`）。
 *
 * 为什么不用 `Bitmap.compress`：它在 quality=100 时可能输出 4:4:4，而设备按
 * yuvj420p 解帧。走 NV21 + `YuvImage` 的路径和设计工具的 ffmpeg 命令等价。
 */
internal class MjpgFrameEncoder(
    private val width: Int,
    private val height: Int,
    private val quality: Int,
) {
    private val yuv = ByteArray(width * height * 3 / 2)

    fun encode(rgba: ByteArray): ByteArray {
        val n = width * height
        // NV21 内存布局:Y 平面(n 字节)后面接**交织**的 VU(每 2×2 块 2 字节,
        // 先 V 后 U)。写成两个独立平面(I420)会让 YuvImage 解出错色斑。
        for (i in 0 until n) {
            val o = i * 4
            val r = rgba[o].toInt() and 0xFF
            val g = rgba[o + 1].toInt() and 0xFF
            val b = rgba[o + 2].toInt() and 0xFF
            // BT.601 有限范围(video range),与 YuvImage 的语义一致。
            var yy = ((66 * r + 129 * g + 25 * b + 128) shr 8) + 16
            if (yy < 0) yy = 0 else if (yy > 255) yy = 255
            yuv[i] = yy.toByte()
        }

        val blocksPerRow = width / 2
        val blockRows = height / 2
        for (by in 0 until blockRows) {
            for (bx in 0 until blocksPerRow) {
                var rSum = 0
                var gSum = 0
                var bSum = 0
                for (dy in 0 until 2) {
                    val rowBase = ((by * 2 + dy) * width + bx * 2) * 4
                    for (dx in 0 until 2) {
                        val o = rowBase + dx * 4
                        rSum += rgba[o].toInt() and 0xFF
                        gSum += rgba[o + 1].toInt() and 0xFF
                        bSum += rgba[o + 2].toInt() and 0xFF
                    }
                }
                val r = rSum / 4
                val g = gSum / 4
                val b = bSum / 4
                var uu = ((-38 * r - 74 * g + 112 * b + 128) shr 8) + 128
                var vv = ((112 * r - 94 * g - 18 * b + 128) shr 8) + 128
                if (uu < 0) uu = 0 else if (uu > 255) uu = 255
                if (vv < 0) vv = 0 else if (vv > 255) vv = 255
                val at = n + ((by * blocksPerRow + bx) shl 1)
                yuv[at] = vv.toByte()       // NV21: 先 V
                yuv[at + 1] = uu.toByte()   //       后 U
            }
        }

        val baos = ByteArrayOutputStream()
        YuvImage(yuv, ImageFormat.NV21, width, height, null)
            .compressToJpeg(Rect(0, 0, width, height), quality.coerceIn(1, 100), baos)
        return baos.toByteArray()
    }
}
