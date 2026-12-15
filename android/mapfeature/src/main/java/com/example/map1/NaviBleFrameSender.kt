package com.example.map1

import android.util.Log
import com.example.map1.navi.NaviBleTransport
import com.example.map1.navi.NaviFramePreview
import com.example.map1.navi.NaviPerfStats
import com.example.map1.navi.NaviTransport
import kotlinx.coroutines.*
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.CRC32

/**
 * Dashboard projection sender for HoneyProtocol.
 *
 * Transport: L1 (0xAB / big-endian / CRC-16-ARC over payload only) carried by
 * whatever [NaviTransport] the caller supplies -- the HMIS private service
 * (0xFFC1 write, 0xFFC2 notify) on BLE, or an SPP/RFCOMM socket on Classic.
 * Nothing below this line knows which.
 * Application: 0x10 file transfer, one JPEG frame = one file session:
 *
 *   BEGIN_REQ(total, chunk) -> BEGIN_RSP(status, chunk)
 *   DATA(seq, bytes) x N          (streaming: ACK request bit = 0)
 *   END_REQ(crc32)          -> END_RSP(status, error_code)
 *
 * Streaming mode: data frames never request an L1 ACK, so a whole frame is one
 * uninterrupted burst. Loss is detected by the device's DATA sequence check
 * (XFER_ABORT) or by the CRC32 in END_REQ, and costs exactly one frame.
 */
/** Values carried by 0x05 / 0x2B. Sizes in pixels/bytes, limits only. */
data class DeviceInfo(
    val width: Int,
    val height: Int,
    val jpegMaxBytes: Int,
    /** JPEG quality the device recommends for its area (10..100). */
    val quality: Int,
    val features: Int,
    val chunkMax: Int,
    /** Sampling rate the device asks for; 0 when the device did not request one. */
    val requestedFps: Int,
)

class NaviFrameSender(
    private val transport: NaviTransport = NaviBleTransport(),
    private val onStatus: (CastStatus) -> Unit = {},
    private val onState: (State) -> Unit = {},
) {
    enum class State { IDLE, OPENING, SENDING, ERROR }

    init {
        /* Inbound L1 frames arrive already reassembled by the transport. */
        transport.onData = { bytes -> onNotify(bytes) }
    }

    companion object {
        private const val TAG = "NaviBleSender"

        // HoneyProtocol 3.12 file transfer
        private const val CMD_XFER = 0x10
        private const val KEY_BEGIN_REQ = 0x01
        private const val KEY_BEGIN_RSP = 0x02
        private const val KEY_DATA = 0x03
        private const val KEY_END_REQ = 0x05
        private const val KEY_END_RSP = 0x06
        private const val KEY_ABORT = 0x07

        private const val FILE_TYPE_IMAGE = 0x01

        // HoneyProtocol 3.5 data command: device information (projection limits)
        private const val CMD_DATA = 0x05
        private const val KEY_INFO_REQ = 0x0B
        private const val KEY_INFO_RSP = 0x2B
        private const val INFO_ID_AREA = 0x01
        private const val INFO_ID_JPEG_MAX = 0x02
        private const val INFO_ID_QUALITY = 0x03
        private const val INFO_ID_FEATURES = 0x04
        private const val INFO_ID_CHUNK_MAX = 0x05
        private const val INFO_ID_FPS_REQ = 0x06
        private const val INFO_TIMEOUT_MS = 1200L

    /** The device-info request is retried once; see queryDeviceInfo(). */
    private const val INFO_ATTEMPTS = 2
    private const val INFO_RETRY_DELAY_MS = 300L

        // L1 header bits (2.3.2)
        private const val L1_SYNC = 0xAB
        private const val L1_HDR = 8
        private const val L1_ACK_REQ = 0x40
        private const val L1_BIT_ERR = 0x20
        private const val L1_BIT_ACK = 0x10
        private const val L1_CTRL_ACK = 0x10

        // Overhead of one DATA L1 frame: L1(8) + L2 header(5) + seq(2)
        private const val DATA_OVERHEAD = L1_HDR + 5 + 2

        private const val CHUNK_REQUEST = 512
        /** Consecutive uncommitted frames before the failure becomes user-visible. */
        private const val FAIL_VISIBLE_AFTER = 3
        /** No END_RSP within this window means the device is gone or wedged. */
        private const val END_RSP_TIMEOUT_MS = 1500L

        /* The device aborts the 0x10 session when no DATA arrives for 10 s
         * (NAVI_FILE_SESSION_TIMEOUT_MS) and a non-ERROR abort drops the GUI back
         * to the QR page. An unchanged screen is therefore never skipped for
         * longer than this: past the deadline the identical JPEG is resent, which
         * costs one frame per window instead of the whole link. */
        private const val KEEPALIVE_MS = 5_000L
        private const val BEGIN_TIMEOUT_MS = 3000L

        /* Sliding window: keep up to WINDOW L1 frames unacknowledged and never
         * block per packet. An ACK is only *requested* every WINDOW-th frame; the
         * sender stalls only when the window is exhausted, so the pipeline stays
         * full while the device still gets a bounded backlog. */
        private const val WINDOW = 256
        private const val WINDOW_TIMEOUT_MS = 150L
    }

    @Volatile var state = State.IDLE
        private set

    /** Limits reported by 0x05 / 0x2B; null until the device answers. */
    @Volatile var deviceInfo: DeviceInfo? = null
        private set

    private val running = AtomicBoolean(false)
    private var senderJob: Job? = null
    private val scope = CoroutineScope(Dispatchers.Default + SupervisorJob())

    /** L1 sequence: one counter for the whole connection, wraps at 16 bits. */
    private val l1Seq = AtomicInteger(0)

    /** Serializes L1 frames so two frames never interleave on the wire. */
    private val sendMutex = Mutex()

    /** Single-slot response mailbox written by the GATT thread. */
    private val rspLock = Any()
    private var rspKey = -1
    private var rspValue: ByteArray? = null

    /** L1 seq of the newest success ACK seen on 0xFFC2. */
    @Volatile private var lastAckSeq = -1
    /** Reason of the last device XFER_ABORT for this session, -1 when none. */
    @Volatile private var abortReason = -1

    private var agreedChunk = 0
    private var lastNaviSeq = -1

    /** CRC32 of the JPEG last handed to the transport; -1 before the first frame. */
    private var lastSentCrc = -1L
    /** Frames skipped because the screen was byte-identical to the last send. */
    private var skippedUnchanged = 0L
    /** Wall-clock ms of the last JPEG handed to the transport, for [KEEPALIVE_MS]. */
    private var lastSentMs = 0L

    /** Async session state: the BEGIN/END responses no longer gate the next frame. */
    @Volatile private var beginRejected = false
    @Volatile private var frameStartNs = 0L
    @Volatile private var frameBytes = 0
    @Volatile private var frameIdx = 0
    @Volatile private var frameJpeg: ByteArray? = null

    /** Consecutive frames the device did not commit (BEGIN rejected / END failed). */
    @Volatile private var failStreak = 0
    /** seq of the frame we already retried, so a broken link cannot loop forever. */
    @Volatile private var retriedSeq = -1
    /** Frame to resend once before taking a newer one. */
    @Volatile private var retryJpeg: ByteArray? = null

    /** Set when END_REQ goes out, cleared by any END_RSP; guards a dead device. */
    @Volatile private var endPending = false
    @Volatile private var endSentMs = 0L

    private var fps = 5
    private var width = 400
    private var height = 480

    /** Device-side DATA chunk ceiling; overwritten by 0x2B when it arrives. */
    private var chunkCeiling = 241

    /** Completed by the GATT thread when the 0x2B answer arrives. */
    private var infoDeferred: CompletableDeferred<DeviceInfo?>? = null

    // ═══════════════════════════════════════════════════════════════
    // Public API
    // ═══════════════════════════════════════════════════════════════

    fun start(w: Int, h: Int, fps: Int) {
        if (running.get()) return
        width = w; height = h; this.fps = fps

        running.set(true)
        state = State.IDLE
        l1Seq.set(0)
        agreedChunk = 0
        lastNaviSeq = -1
        lastSentCrc = -1L
        skippedUnchanged = 0L
        lastSentMs = 0L

        onStatus(CastStatus.Initializing)

        if (transport.maxPayload < DATA_OVERHEAD + 1) {
            onStatus(CastStatus.MtuTooSmall)
            state = State.ERROR
            onState(state)
            running.set(false)
            return
        }

        state = State.SENDING
        onState(state)
        onStatus(CastStatus.Initializing)
        senderJob = scope.launch {
            // SPP opens its socket here: the page + RFCOMM handshake blocks, so
            // the transport hops to IO internally. On BLE the link is already up
            // when start() is called and open() only reports readiness.
            if (!transport.open()) {
                onStatus(CastStatus.DeviceDisconnected)
                state = State.ERROR
                onState(state)
                running.set(false)
                return@launch
            }
            queryDeviceInfo()
            // The peripheral's own connection-parameter request lands right after
            // connect and can cancel the high-priority scheduling Android had
            // granted. Re-apply it now that the link has settled: the priority is
            // what decides how many packets the controller packs into one
            // connection event, and that is what bounds the stream.
            transport.requestHighThroughput()
            onStatus(CastStatus.Started)
            frameLoop()
        }
    }

    fun stop() {
        if (!running.getAndSet(false)) return
        senderJob?.cancel()
        senderJob = null
        scope.launch {
            sendMutex.withLock { sendAbort(0x00) }
        }
        transport.close()
        state = State.IDLE
        onState(state)
        onStatus(CastStatus.Stopped)
    }

    // ═══════════════════════════════════════════════════════════════
    // Frame loop
    // ═══════════════════════════════════════════════════════════════

    private suspend fun frameLoop() {
        val intervalMs = (1000L / fps).coerceAtLeast(50L)
        // Note: not gated on state == SENDING -- after an error we keep trying, so a
        // transient outage can recover on its own instead of dying silently.
        while (running.get()) {
            val cycleStartMs = System.currentTimeMillis()

            // Link gone: say so instead of spinning on write failures forever.
            if (!transport.isLinkUp()) {
                onStatus(CastStatus.DeviceDisconnected)
                running.set(false)
                state = State.IDLE
                onState(state)
                return
            }

            // END_REQ delivered but the device never answered: it either died or the
            // notify was lost. Count it so the failure surfaces like any other.
            if (endPending && System.currentTimeMillis() - endSentMs > END_RSP_TIMEOUT_MS) {
                endPending = false
                noteFailure(FrameFailure.AckMissing)
            }

            val retry = retryJpeg
            if (retry != null) {
                retryJpeg = null
                sendFrame(retry)
            } else {
                val frame = NaviFramePreview.latestFrame.value
                if (frame != null && frame.seq != lastNaviSeq) {
                    lastNaviSeq = frame.seq
                    // 只发变化帧: an unchanged screen re-encodes to a byte-identical
                    // JPEG (the encoder is deterministic), so a CRC32 over the
                    // compressed bytes is a free change detector -- no decode and no
                    // pixel compare. Skipping here saves the whole BEGIN/DATA/END
                    // session, not just the payload.
                    val crc = CRC32().apply { update(frame.jpeg) }.value
                    val staleMs = System.currentTimeMillis() - lastSentMs
                    if (crc == lastSentCrc && staleMs < KEEPALIVE_MS) {
                        skippedUnchanged++
                        if (skippedUnchanged == 1L || skippedUnchanged % 50L == 0L) {
                            Log.i(TAG, "unchanged frame seq=${frame.seq} skipped " +
                                "(total $skippedUnchanged); device keeps the last map")
                        }
                    } else {
                        lastSentCrc = crc
                        lastSentMs = System.currentTimeMillis()
                        sendFrame(frame.jpeg)
                    }
                }
            }

            val remainingMs = intervalMs - (System.currentTimeMillis() - cycleStartMs)
            if (remainingMs > 0) {
                delay(remainingMs)
            } else {
                yield()
            }
        }
    }

    /** Sends one JPEG as one 0x10 file session. Returns true when the device committed it. */
    private suspend fun sendFrame(jpeg: ByteArray): Boolean {
        val sendStartNs = System.nanoTime()
        val total = jpeg.size
        if (total == 0) return false

        return sendMutex.withLock {
            val attMax = transport.maxPayload
            val chunkMax = (attMax - DATA_OVERHEAD).coerceAtMost(chunkCeiling)
            if (chunkMax <= 0) return@withLock false

            // Record the frame up front so any failure path below (BEGIN/DATA/END
            // write failures) can schedule a resend of *this* frame.
            frameIdx = lastNaviSeq
            frameJpeg = jpeg

            // ── BEGIN ──────────────────────────────────────────────────────
            clearRsp()
            val beginValue = ByteArray(8)
            beginValue[0] = FILE_TYPE_IMAGE.toByte()
            putU32(beginValue, 1, total.toLong())
            putU16(beginValue, 5, chunkMax)
            beginValue[7] = 0 // no filename

            beginRejected = false
            if (!writeL1Data(buildL2(KEY_BEGIN_REQ, beginValue))) {
                Log.w(TAG, "BEGIN write failed total=$total")
                noteFailure(FrameFailure.BeginWriteFailed)
                return@withLock false
            }
            // The chunk size only depends on the negotiated MTU, so it is learned
            // once and reused: waiting for BEGIN_RSP on every frame would put a
            // full round trip (15-30 ms) on the critical path for no information.
            if (agreedChunk == 0) {
                val beginRsp = awaitRsp(KEY_BEGIN_RSP, BEGIN_TIMEOUT_MS)
                if (beginRsp == null || beginRsp.size < 3) {
                    Log.w(TAG, "BEGIN_RSP timeout/missing")
                    onStatus(CastStatus.DeviceNoResponse)
                    return@withLock false
                }
                val status = beginRsp[0].toInt() and 0xFF
                if (status != 0) {
                    Log.w(TAG, "BEGIN_RSP rejected status=$status")
                    onStatus(CastStatus.DeviceRejected(status))
                    return@withLock false
                }
                agreedChunk = (((beginRsp[1].toInt() and 0xFF) shl 8) or
                    (beginRsp[2].toInt() and 0xFF)).coerceIn(1, chunkMax)
            }

            // ── DATA: sliding window, ACKs are advisory ────────────────────
            // Each frame is a fresh session: rebase the window on the current L1
            // sequence so the previous frame's unacknowledged debt is not carried in.
            lastAckSeq = l1Seq.get() - 1
            val crc = CRC32().apply { update(jpeg) }.value
            var off = 0
            var seq = 0
            var idx = 0
            while (off < total) {
                if (beginRejected) {
                    Log.w(TAG, "BEGIN_RSP rejected mid-frame, dropping frame $lastNaviSeq")
                    noteFailure(FrameFailure.BeginRejected)
                    clearRsp()
                    return@withLock false
                }
                if (!awaitWindowRoom()) {
                    if (abortReason >= 0) {
                        Log.w(TAG, "device ABORT reason=$abortReason at chunk=$seq")
                        onStatus(CastStatus.DeviceAborted(abortReason))
                        clearRsp()
                        return@withLock false
                    }
                    // Window stalled (device stopped ACKing): fall through as best
                    // effort -- the device's seq check and the final CRC32 decide.
                    Log.w(TAG, "window stalled at chunk=$seq, continuing unthrottled")
                    resyncWindow()
                }
                val end = (off + agreedChunk).coerceAtMost(total)
                // v2 parity: blast the whole frame, confirm once at the end.
                // A mid-frame ACK round trip costs a full connection event and
                // was the dominant cost at small frame sizes.
                val wantAck = (end == total)
                if (!writeL1Data(buildDataFrame(seq, jpeg, off, end), requestAck = wantAck)) {
                    Log.w(TAG, "DATA write failed seq=$seq off=$off/$total")
                    noteFailure(FrameFailure.DataWriteFailed)
                    clearRsp()
                    sendAbort(0x01)
                    return@withLock false
                }
                if (abortReason >= 0) {
                    Log.w(TAG, "device ABORT reason=$abortReason at chunk=$seq")
                    onStatus(CastStatus.DeviceAborted(abortReason))
                    clearRsp()
                    return@withLock false
                }
                off = end
                seq = (seq + 1) and 0xFFFF
                idx++
            }

            // ── END + CRC32 ────────────────────────────────────────────────
            frameStartNs = sendStartNs
            frameBytes = total
            val endValue = ByteArray(4)
            putU32(endValue, 0, crc)
            endPending = true
            endSentMs = System.currentTimeMillis()
            if (!writeL1Data(buildL2(KEY_END_REQ, endValue))) {
                Log.w(TAG, "END write failed")
                noteFailure(FrameFailure.EndWriteFailed)
                return@withLock false
            }
            // END_RSP is collected asynchronously (see parseL2): the next frame's
            // BEGIN goes out immediately, so the device's CRC32/commit work overlaps
            // with the following transfer instead of idling the link.
            return@withLock true
        }
    }

    /**
     * One frame was not committed. Surface it (the old behaviour was a silent
     * Log.w, which looked exactly like "projection is running" while the device
     * stayed on the QR page) and schedule a single resend of the same frame.
     */
    private fun noteFailure(why: FrameFailure) {
        failStreak++
        Log.w(TAG, "frame not committed: $why (streak=$failStreak seq=$frameIdx)")
        val idx = frameIdx
        if (idx != retriedSeq && frameJpeg != null) {
            retriedSeq = idx
            retryJpeg = frameJpeg
        }
        if (failStreak == FAIL_VISIBLE_AFTER) {
            onStatus(CastStatus.FramesDropped(failStreak, why))
            if (state != State.ERROR) {
                state = State.ERROR
                onState(state)
            }
        }
    }

    private fun noteSuccess() {
        if (failStreak >= FAIL_VISIBLE_AFTER && state == State.ERROR) {
            state = State.SENDING
            onState(state)
            onStatus(CastStatus.Recovered)
        }
        failStreak = 0
    }

    private suspend fun sendAbort(reason: Int) {
        writeL1Data(buildL2(KEY_ABORT, byteArrayOf(reason.toByte())))
        Log.i(TAG, "→ XFER_ABORT reason=$reason")
    }

    // ═══════════════════════════════════════════════════════════════
    // Inbound notify (GATT thread) — parse L1 frames, stash 0x10 replies
    // ═══════════════════════════════════════════════════════════════

    fun onNotify(value: ByteArray) {
        var idx = 0
        while (idx + L1_HDR <= value.size) {
            if ((value[idx].toInt() and 0xFF) != L1_SYNC) { idx++; continue }
            val ctrl = value[idx + 1].toInt() and 0xFF
            val len = ((value[idx + 2].toInt() and 0xFF) shl 8) or
                (value[idx + 3].toInt() and 0xFF)
            if (idx + L1_HDR + len > value.size) break
            val seq = ((value[idx + 6].toInt() and 0xFF) shl 8) or
                (value[idx + 7].toInt() and 0xFF)

            if ((ctrl and L1_BIT_ACK) != 0) {
                if ((ctrl and L1_BIT_ERR) != 0) {
                    Log.w(TAG, "← L1 NAK seq=$seq")
                } else {
                    lastAckSeq = seq
                }
            } else if ((ctrl and L1_ACK_REQ) != 0) {
                // Device never asks for ACKs on responses today, but honour it.
                val ack = buildL1Frame(L1_CTRL_ACK, ByteArray(0), seq)
                scope.launch { transport.write(ack) }
            }

            if (len >= 5) {
                val payload = value.copyOfRange(idx + L1_HDR, idx + L1_HDR + len)
                parseL2(payload)
            }
            idx += L1_HDR + len
        }
    }

    private fun parseL2(payload: ByteArray) {
        if (payload.size < 5) return
        val cmd = payload[0].toInt() and 0xFF
        val key = payload[2].toInt() and 0xFF
        val vLen = ((payload[3].toInt() and 0xFF) shl 8) or (payload[4].toInt() and 0xFF)
        if (5 + vLen > payload.size) return
        val v = payload.copyOfRange(5, 5 + vLen)

        if (cmd == CMD_DATA) {
            if (key == KEY_INFO_RSP) {
                val info = parseDeviceInfo(v)
                if (info == null) Log.w(TAG, "← 0x2B malformed, keeping defaults")
                infoDeferred?.complete(info)
            }
            return
        }
        if (cmd != CMD_XFER) return

        if (key == KEY_ABORT) {
            abortReason = if (v.isNotEmpty()) v[0].toInt() and 0xFF else 0
            Log.w(TAG, "← XFER_ABORT reason=$abortReason")
            return
        }
        when (key) {
            KEY_BEGIN_RSP -> {
                // Only the first frame waits; anything later just needs to be
                // watched for a rejection so the DATA burst can bail out early.
                if (v.isNotEmpty() && (v[0].toInt() and 0xFF) != 0) beginRejected = true
                synchronized(rspLock) {
                    rspKey = key
                    rspValue = v
                }
            }
            KEY_END_RSP -> {
                run {
                    endPending = false
                    val status = if (v.isNotEmpty()) v[0].toInt() and 0xFF else 0xFF
                    if (status == 0) {
                        val ms = (System.nanoTime() - frameStartNs) / 1_000_000L
                        NaviPerfStats.onSendThroughput(
                            if (ms > 0) frameBytes * 1_000L / ms else frameBytes.toLong(),
                        )
                        NaviPerfStats.onSent(frameIdx, ms, 0)
                        // Diagnosis hook: separates "the frame shrank" from "the
                        // link got slower" -- kbps alone cannot tell them apart.
                        val chunks = if (agreedChunk > 0) (frameBytes + agreedChunk - 1) / agreedChunk else 0
                        Log.i(TAG, "frame ok bytes=$frameBytes chunk=$agreedChunk chunks=$chunks " +
                            "ms=$ms perChunk=${if (chunks > 0) ms.toDouble() / chunks else 0.0}")
                        noteSuccess()
                    } else {
                        val err = if (v.size > 1) v[1].toInt() and 0xFF else 0
                        Log.w(TAG, "END_RSP failed status=$status err=$err")
                        noteFailure(FrameFailure.Rejected(status, err))
                    }
                }
            }
            else -> Log.d(TAG, "← 0x10 key=0x${Integer.toHexString(key)} ignored")
        }
    }

    /**
     * 0x05 / 0x0B: ask the device for its projection area and limits. A device
     * running older firmware simply does not answer; the defaults stay in place.
     */
    private suspend fun queryDeviceInfo(): DeviceInfo? {
        deviceInfo?.let { return it }

        // This is the first thing that ever writes, so it is also where a
        // transport that is not up yet gets its chance: on BLE the link is
        // already there (open() is a readiness check), on SPP this is the
        // blocking RFCOMM connect.
        if (!transport.isLinkUp() && !transport.open()) {
            Log.w(TAG, "device info: transport not available")
            return null
        }

        // Two attempts: right after the RFCOMM channel opens the device may not
        // have routed its first L2 frame yet, and the request is lost. That race
        // is what produced "device info: no answer" on the classic link.
        repeat(INFO_ATTEMPTS) { attempt ->
            if (attempt > 0) delay(INFO_RETRY_DELAY_MS)

            val deferred = CompletableDeferred<DeviceInfo?>()
            infoDeferred = deferred
            if (!writeL1Data(buildL2(CMD_DATA, 1, KEY_INFO_REQ, ByteArray(0)))) {
                infoDeferred = null
                Log.w(TAG, "device info request write failed")
                return null
            }
            val info = withTimeoutOrNull(INFO_TIMEOUT_MS) { deferred.await() }
            infoDeferred = null
            if (info != null) {
                deviceInfo = info
                applyDeviceInfo(info)
                return info
            }
        }
        Log.i(TAG, "device info: no answer, keeping ${width}x$height @${fps}fps")
        return null
    }

    /**
     * Asks the device for its projection limits without starting the stream, so
     * the caller can size the capture surface before the first frame exists.
     */
    suspend fun probeDeviceInfo(): DeviceInfo? = queryDeviceInfo()

    /**
     * Brings the transport up without starting a stream. The GATT carrier is
     * already connected by the time the dashboard is usable, but the SPP carrier
     * (a BT-only meter) only opens when someone asks for it -- and both
     * [probeDeviceInfo] and [start] need it. Without this the area/FPS query
     * times out and the capture falls back to the default size.
     */
    suspend fun ensureLink(): Boolean = withContext(Dispatchers.IO) {
        if (transport.isLinkUp()) {
            true
        } else {
            transport.open()
        }
    }

    private fun applyDeviceInfo(i: DeviceInfo) {
        if (i.width > 0 && i.height > 0 && (i.width != width || i.height != height)) {
            Log.i(TAG, "device area ${i.width}x${i.height} replaces ${width}x$height")
            width = i.width
            height = i.height
        }
        // The device states the sampling rate it wants; there is no range any more,
        // so accept it as long as it is a sane frame rate.
        if (i.requestedFps in 1..60) {
            fps = i.requestedFps
            Log.i(TAG, "device requests ${i.requestedFps}fps")
        }
        if (i.chunkMax > 0) chunkCeiling = i.chunkMax
        // 连接阶段也会调用一次（预握手），此时还没开始投屏，不必弹状态条。
        if (running.get()) onStatus(CastStatus.DeviceArea(width, height))
    }

    /** TLV list: id(1) + length(2, BE) + value. Unknown ids are ignored. */
    private fun parseDeviceInfo(v: ByteArray): DeviceInfo? {
        var i = 0
        var w = 0
        var h = 0
        var jpegMax = 0
        var quality = 0
        var feats = 0
        var chunk = 241
        var fpsReq = 0

        while (i + 3 <= v.size) {
            val id = v[i].toInt() and 0xFF
            val len = u16(v, i + 1)
            i += 3
            if (len < 0 || i + len > v.size) break
            when (id) {
                INFO_ID_AREA -> if (len >= 4) { w = u16(v, i); h = u16(v, i + 2) }
                INFO_ID_JPEG_MAX -> if (len >= 4) jpegMax = u32(v, i)
                INFO_ID_QUALITY -> if (len >= 1) quality = v[i].toInt() and 0xFF
                INFO_ID_FEATURES -> if (len >= 4) feats = u32(v, i)
                INFO_ID_CHUNK_MAX -> if (len >= 2) chunk = u16(v, i)
                INFO_ID_FPS_REQ -> if (len >= 1) fpsReq = v[i].toInt() and 0xFF
            }
            i += len
        }
        if (w <= 0 || h <= 0) return null
        return DeviceInfo(w, h, jpegMax, quality, feats, chunk, fpsReq)
    }

    private fun clearRsp() {
        abortReason = -1
        synchronized(rspLock) { rspKey = -1; rspValue = null }
    }

    /** Frames handed to the controller but not yet acknowledged by the device. */
    private fun inFlight(): Int = (l1Seq.get() - 1) - lastAckSeq

    /**
     * Waits only while the window is full. Returns false when the wait timed out
     * (the caller then continues unthrottled instead of dropping the frame).
     */
    private suspend fun awaitWindowRoom(): Boolean {
        if (inFlight() < WINDOW) return true
        val deadline = System.currentTimeMillis() + WINDOW_TIMEOUT_MS
        while (running.get() && inFlight() >= WINDOW) {
            if (abortReason >= 0) return false
            if (System.currentTimeMillis() >= deadline) return false
            delay(1)
        }
        return true
    }

    /** Pretend everything outstanding is acknowledged so the window reopens. */
    private fun resyncWindow() {
        lastAckSeq = l1Seq.get() - 1
    }

    private suspend fun awaitRsp(key: Int, timeoutMs: Long): ByteArray? {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (running.get() && System.currentTimeMillis() < deadline) {
            if (abortReason >= 0) return null
            synchronized(rspLock) {
                if (rspKey == key) {
                    val v = rspValue
                    rspKey = -1
                    rspValue = null
                    return v
                }
            }
            delay(4)
        }
        return null
    }

    // ═══════════════════════════════════════════════════════════════
    // L1 / L2 builders
    // ═══════════════════════════════════════════════════════════════

    /** Data frame; [requestAck] sets L1 bit6 so the device answers with an ACK. */
    private suspend fun writeL1Data(payload: ByteArray, requestAck: Boolean = false): Boolean {
        val ctrl = if (requestAck) L1_ACK_REQ else 0x00
        val frame = buildL1Frame(ctrl, payload, l1Seq.getAndIncrement() and 0xFFFF)
        return transport.write(frame)
    }

    private fun buildDataFrame(seq: Int, jpeg: ByteArray, from: Int, to: Int): ByteArray {
        val n = to - from
        val out = ByteArray(5 + 2 + n)
        out[0] = CMD_XFER.toByte()
        out[1] = 0
        out[2] = KEY_DATA.toByte()
        putU16(out, 3, 2 + n)
        putU16(out, 5, seq)
        System.arraycopy(jpeg, from, out, 7, n)
        return out
    }

    private fun buildL2(key: Int, value: ByteArray): ByteArray =
        buildL2(CMD_XFER, 0, key, value)

    private fun buildL2(cmd: Int, version: Int, key: Int, value: ByteArray): ByteArray {
        val out = ByteArray(5 + value.size)
        out[0] = cmd.toByte()
        out[1] = ((version shl 4) and 0xF0).toByte()
        out[2] = key.toByte()
        putU16(out, 3, value.size)
        System.arraycopy(value, 0, out, 5, value.size)
        return out
    }

    private fun buildL1Frame(ctrl: Int, payload: ByteArray, seq: Int): ByteArray {
        val crc = crc16(payload)
        val frame = ByteArray(L1_HDR + payload.size)
        frame[0] = L1_SYNC.toByte()
        frame[1] = ctrl.toByte()
        putU16(frame, 2, payload.size)
        putU16(frame, 4, crc)
        putU16(frame, 6, seq)
        System.arraycopy(payload, 0, frame, L1_HDR, payload.size)
        return frame
    }

    /** CRC-16/ARC: poly 0x8005 reflected (0xA001), init 0x0000, xorout 0x0000. */
    private fun crc16(data: ByteArray): Int {
        var crc = 0x0000
        for (b in data) {
            crc = crc xor (b.toInt() and 0xFF)
            for (j in 0 until 8) {
                crc = if ((crc and 1) != 0) (crc shr 1) xor 0xA001 else crc shr 1
            }
        }
        return crc and 0xFFFF
    }

    private fun u16(buf: ByteArray, at: Int): Int =
        ((buf[at].toInt() and 0xFF) shl 8) or (buf[at + 1].toInt() and 0xFF)

    private fun u32(buf: ByteArray, at: Int): Int =
        ((buf[at].toInt() and 0xFF) shl 24) or ((buf[at + 1].toInt() and 0xFF) shl 16) or
            ((buf[at + 2].toInt() and 0xFF) shl 8) or (buf[at + 3].toInt() and 0xFF)

    private fun putU16(buf: ByteArray, at: Int, v: Int) {
        buf[at] = ((v shr 8) and 0xFF).toByte()
        buf[at + 1] = (v and 0xFF).toByte()
    }

    private fun putU32(buf: ByteArray, at: Int, v: Long) {
        buf[at] = ((v shr 24) and 0xFF).toByte()
        buf[at + 1] = ((v shr 16) and 0xFF).toByte()
        buf[at + 2] = ((v shr 8) and 0xFF).toByte()
        buf[at + 3] = (v and 0xFF).toByte()
    }
}

/**
 * The sender used to be BLE-only and is now transport agnostic, hence the
 * class name. To project over Bluetooth Classic instead of GATT, build it with
 * the SPP transport (the device runs an SPP server on channel 1):
 *
 *     val sender = NaviFrameSender(
 *         transport = NaviSppTransport(context, meterMacAddress),
 *         onStatus = { ... },
 *     )
 */
