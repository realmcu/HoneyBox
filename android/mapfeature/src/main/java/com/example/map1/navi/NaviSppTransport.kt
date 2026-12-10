package com.example.map1.navi

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothSocket
import android.content.Context
import android.os.SystemClock
import android.util.Log
import com.example.map1.ClassicLink
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import java.io.IOException
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/**
 * SPP carrier: the same HoneyProtocol L1 byte stream as [NaviBleTransport],
 * carried by a Bluetooth Classic RFCOMM socket.
 *
 * The device runs an SPP server on channel 1 (SDP record registered from
 * hmi_spp_carrier.c), so everything here is client side: page the meter, open
 * the RFCOMM channel, then read and write L1 frames over the socket.
 *
 * Two differences from GATT are handled here rather than leaking upward:
 *
 *  1. A socket is a byte stream, not a message stream. A single read can hold
 *     two frames, half a frame, or a stray byte, so [feed] reassembles L1
 *     frames and only ever emits complete ones -- the parser in
 *     [NaviFrameSender] assumes boundaries.
 *  2. Writing blocks when the peer stops reading. A dedicated writer thread
 *     plus a small queue keeps that off the protocol coroutine, which is what
 *     lets the sender blast a whole JPEG without stalling on the radio.
 */
@SuppressLint("MissingPermission")
class NaviSppTransport(
    context: Context,
    private val macAddress: String,
    private val serviceUuid: UUID = SPP_UUID,
    private val onStatus: (String) -> Unit = {},
) : NaviTransport {

    /** One L1 frame. The device caps its DATA chunks at 241 bytes plus the 15
     *  bytes of L1/L2/seq overhead, so a frame never exceeds this. */
    override val maxPayload: Int = L1_MAX_FRAME

    override var onData: ((ByteArray) -> Unit)? = null

    private val adapter = (context.applicationContext
        .getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager)?.adapter

    /** Needed to listen for ACTION_BOND_STATE_CHANGED while pairing. */
    private val appContext: Context = context.applicationContext

    @Volatile private var socket: BluetoothSocket? = null
    @Volatile private var running = false

    private var readerThread: Thread? = null
    private var writerThread: Thread? = null
    private val writeQueue = LinkedBlockingQueue<ByteArray>(WRITE_QUEUE_DEPTH)

    /** L1 reassembly buffer; a frame is at most [L1_MAX_FRAME] bytes. */
    private val rx = ByteArray(L1_MAX_FRAME * 2)
    private var rxLen = 0

    override fun isLinkUp(): Boolean = running && socket?.isConnected == true

    /**
     * Creates the Classic bond when this phone has never paired with the meter
     * over BR/EDR.
     *
     * Android keeps the LE bond and the Classic bond as two separate records, so
     * a phone that already streams over GATT still has no Classic bond -- and
     * RFCOMM refuses to connect without one. The meter is PAIRABLE with
     * NoInputNoOutput, so this completes as Just Works with no user interaction.
     */
    @SuppressLint("MissingPermission")
    private suspend fun ensureBonded(device: BluetoothDevice): Boolean {
        if (device.bondState == BluetoothDevice.BOND_BONDED) return true

        if (device.bondState != BluetoothDevice.BOND_BONDING) {
            onStatus("SPP: 正在配对…")
            if (!device.createBond()) {
                Log.w(TAG, "createBond() refused, state=${device.bondState}")
                return false
            }
        } else {
            onStatus("SPP: 等待配对完成…")
        }

        // Poll bondState instead of listening for ACTION_BOND_STATE_CHANGED:
        // that broadcast is sent by the Bluetooth process, and a receiver
        // registered RECEIVER_NOT_EXPORTED never sees it on some OEM builds --
        // the bond completed while this code was still waiting for a callback and
        // reported failure. Polling cannot miss it.
        val start = SystemClock.elapsedRealtime()
        var sawBonding = false

        while (SystemClock.elapsedRealtime() - start < BOND_TIMEOUT_MS) {
            when (device.bondState) {
                BluetoothDevice.BOND_BONDED -> {
                    Log.i(TAG, "bonded after ${SystemClock.elapsedRealtime() - start} ms")
                    return true
                }
                BluetoothDevice.BOND_BONDING -> sawBonding = true
                BluetoothDevice.BOND_NONE -> {
                    // NONE only means "failed" once we have seen BONDING; before
                    // that it is simply "createBond has not started yet".
                    if (sawBonding) {
                        Log.w(TAG, "pairing failed: back to BOND_NONE")
                        onStatus("SPP: 配对被拒绝")
                        return false
                    }
                }
            }
            delay(BOND_POLL_MS)
        }

        Log.w(TAG, "pairing timed out, state=${device.bondState}")
        onStatus("SPP: 配对超时，请在系统蓝牙设置里确认该设备")
        return false
    }

    private val openLock = Mutex()

    override suspend fun open(): Boolean = openLock.withLock {
        withContext(Dispatchers.IO) {
            if (isLinkUp()) return@withContext true

            val bt = adapter
            if (bt == null || !bt.isEnabled) {
                onStatus("SPP: 蓝牙未开启")
                return@withContext false
            }

            return@withContext try {
            // Discovery kills connect attempts on most stacks; the meter is
            // already known by address, so stop it first.
            if (bt.isDiscovering) bt.cancelDiscovery()

            val device = bt.getRemoteDevice(macAddress)

            // An RFCOMM connect to an unbonded device fails outright on Android;
            // the classic bond is a *separate* bond from the LE one, so the first
            // run always has to create it. Device side is PAIRABLE with
            // NoInputNoOutput, so this is Just Works and needs no user input.
            if (!ensureBonded(device)) {
                onStatus("SPP: 配对失败，回退 BLE")
                return@withContext false
            }

            val sock = device.createRfcommSocketToServiceRecord(serviceUuid)
            // A powered-off peer never answers the page, and Android's RFCOMM
            // connect then blocks for tens of seconds before throwing. Close the
            // socket from a watchdog so the dashboard can report the failure
            // within a few seconds instead of after half a minute.
            val watchdog = Thread {
                try {
                    Thread.sleep(CONNECT_WATCHDOG_MS)
                    if (!sock.isConnected) runCatching { sock.close() }
                } catch (_: InterruptedException) {
                }
            }.apply {
                isDaemon = true
                start()
            }
            try {
                sock.connect()
            } finally {
                watchdog.interrupt()
            }

            socket = sock
            rxLen = 0
            writeQueue.clear()
            running = true
            ClassicLink.set(true)
            startWriter(sock)
            startReader(sock)

            onStatus("SPP: 已连接 $macAddress")
            true
        } catch (e: Exception) {
            // SecurityException (no BLUETOOTH_CONNECT) and IOException (peer
            // out of range, not paired, SDP says no SPP) land here alike; the
            // caller only needs "this carrier is not usable right now".
            Log.w(TAG, "SPP connect failed: ${e.message}", e)
            onStatus("SPP: 连接失败 ${e.message}")
            teardown()
            false
        }
        }
    }

    override suspend fun write(bytes: ByteArray): Boolean {
        if (!isLinkUp()) return false
        // The classic link is slower than the frame source, so the queue fills
        // up regularly. Waiting for room is the backpressure the GATT carrier
        // gets for free by suspending on its write callback; returning false
        // here instead made the sender count "3 frames in a row not delivered
        // (DATA write failed)", abort the session and restart it -- which is
        // what flickered the dashboard between the live map and the placeholder.
        // A dead link still fails fast through `running`/`isLinkUp`.
        return withContext(Dispatchers.IO) {
            while (running) {
                if (writeQueue.offer(bytes, WRITE_QUEUE_WAIT_MS, TimeUnit.MILLISECONDS)) {
                    return@withContext true
                }
            }
            false
        }
    }

    override fun requestHighThroughput() {
        // Nothing to negotiate: BR/EDR has no connection interval, and ERTM
        // was settled by the device when the channel was opened.
    }

    override fun close() {
        teardown()
    }

    private fun startWriter(sock: BluetoothSocket) {
        writerThread = Thread({
            try {
                val out = sock.outputStream
                val batch = ByteArray(WRITE_BATCH_MAX)
                var pending: ByteArray? = null
                while (running) {
                    val first = pending ?: try {
                        writeQueue.take()
                    } catch (_: InterruptedException) {
                        break
                    }
                    pending = null

                    var len = first.size
                    System.arraycopy(first, 0, batch, 0, len)
                    // A socket is a byte stream: several L1 frames may share one
                    // RFCOMM frame. Sending one 256-byte frame per write made every
                    // ACL packet carry 256 instead of ~990 bytes, i.e. ~60% of the
                    // baseband time went to headers. Coalesce up to the peer's
                    // RFCOMM frame size before handing a write to the stack. The
                    // last frame is allowed to straddle two writes -- the reader on
                    // the device reassembles by the L1 sync/length, so that is safe
                    // and it keeps every write exactly frame-sized.
                    while (len < WRITE_BATCH_MAX) {
                        // Waiting a few ms for more frames is what actually forms a
                        // full RFCOMM frame: the sender and this thread run in
                        // parallel, so a plain poll() usually returns null and the
                        // link ends up carrying 266-byte ACL packets (73% of the
                        // 18:16 capture) instead of ~990-byte ones.
                        val next = pending
                            ?: writeQueue.poll(BATCH_WAIT_MS, TimeUnit.MILLISECONDS)
                            ?: break
                        val take = minOf(next.size, WRITE_BATCH_MAX - len)
                        System.arraycopy(next, 0, batch, len, take)
                        len += take
                        pending = if (take == next.size) null else next.copyOfRange(take, next.size)
                    }
                    out.write(batch, 0, len)
                    out.flush()
                }
            } catch (e: IOException) {
                Log.w(TAG, "SPP writer stopped: ${e.message}")
                teardown()
            }
        }, "NaviSppWriter").apply { start() }
    }

    private fun startReader(sock: BluetoothSocket) {
        readerThread = Thread({
            val buf = ByteArray(READ_CHUNK)
            try {
                val input = sock.inputStream
                while (running) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    feed(buf, n)
                }
            } catch (e: IOException) {
                Log.w(TAG, "SPP reader stopped: ${e.message}")
            } finally {
                // Peer closed or the link dropped: from the sender's point of
                // view this is a dead transport, and isLinkUp() says so.
                teardown()
            }
        }, "NaviSppReader").apply { start() }
    }

    /** Append bytes and emit every complete L1 frame they contain. */
    private fun feed(chunk: ByteArray, count: Int) {
        var src = 0
        while (src < count) {
            val room = rx.size - rxLen
            val n = minOf(room, count - src)
            System.arraycopy(chunk, src, rx, rxLen, n)
            rxLen += n
            src += n
            drainFrames()
            if (rxLen == rx.size) {
                // Buffer filled without a usable boundary: the stream is out of
                // sync (garbage or a foreign protocol). Drop it and resync.
                Log.w(TAG, "SPP: rx resync, dropping ${rx.size} bytes")
                rxLen = 0
            }
        }
    }

    private fun drainFrames() {
        var idx = 0
        while (idx + L1_HDR <= rxLen) {
            if ((rx[idx].toInt() and 0xFF) != L1_SYNC) {
                idx++
                continue
            }
            val len = ((rx[idx + 2].toInt() and 0xFF) shl 8) or (rx[idx + 3].toInt() and 0xFF)
            if (len > L1_MAX_PAYLOAD) {
                idx++
                continue
            }
            if (idx + L1_HDR + len > rxLen) break
            onData?.invoke(rx.copyOfRange(idx, idx + L1_HDR + len))
            idx += L1_HDR + len
        }
        if (idx > 0) {
            System.arraycopy(rx, idx, rx, 0, rxLen - idx)
            rxLen -= idx
        }
    }

    private fun teardown() {
        if (!running && socket == null) return
        running = false
        ClassicLink.set(false)
        try {
            socket?.close()
        } catch (_: IOException) {
        }
        socket = null
        writeQueue.clear()
        readerThread?.interrupt()
        writerThread?.interrupt()
        readerThread = null
        writerThread = null
    }

    companion object {
        private const val TAG = "NaviSppTransport"

        /** Just Works pairing on a NoInputNoOutput peer takes a second or two;
         *  this only bounds the pathological case where the meter is out of range
         *  or its stack wedges mid-pair. Generous because Android puts a consent
         *  dialog in front of it and a human has to tap it. */
        private const val BOND_TIMEOUT_MS = 60_000L

        /** How often the pairing wait re-reads bondState. */
        private const val BOND_POLL_MS = 200L

        /** Abort a stuck RFCOMM page (peer powered off) after this long. */
        private const val CONNECT_WATCHDOG_MS = 8_000L

        /** Standard Serial Port Profile UUID. */
        val SPP_UUID: UUID = UUID.fromString("00001101-0000-1000-8000-00805F9B34FB")

        private const val L1_SYNC = 0xAB
        private const val L1_HDR = 8
        private const val L1_MAX_PAYLOAD = 248
        private const val L1_MAX_FRAME = L1_HDR + L1_MAX_PAYLOAD

        private const val READ_CHUNK = 1024
        private const val WRITE_QUEUE_DEPTH = 16

        /** Peer's RFCOMM frame size: one socket write up to this becomes one
         *  RFCOMM frame, so it is also the coalescing bound. */
        private const val WRITE_BATCH_MAX = 990

        /** How long the writer waits for more frames to fill one RFCOMM frame. */
        private const val BATCH_WAIT_MS = 4L

        /** How long one [write] waits for queue room before re-checking the
         *  link. A dead socket is caught by [running]/[isLinkUp] within this
         *  window, so a failed link cannot hang the sender. */
        private const val WRITE_QUEUE_WAIT_MS = 200L
    }
}
