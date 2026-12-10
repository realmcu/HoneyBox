package com.example.map1.navi

import com.example.map1.VehicleBleManager

/**
 * The byte pipe that carries HoneyProtocol L1 frames, independent of which
 * radio it runs on.
 *
 * [NaviFrameSender] owns the protocol (BEGIN/DATA/END, L1 framing, CRC, the
 * sliding window) and knows nothing about GATT or sockets; everything
 * transport specific lives behind this interface. Two implementations exist:
 *
 *   [NaviBleTransport] -- GATT write on 0xFFC1 / notify on 0xFFC2
 *   [NaviSppTransport] -- Bluetooth Classic RFCOMM socket (SPP)
 *
 * The contract is deliberately narrow:
 *
 *  - [write] is fire-and-forget from the protocol's point of view. It returns
 *    false only when the bytes could not be handed to the transport at all, so
 *    the sender treats a false exactly like it treats a failed GATT write.
 *  - [onData] delivers *complete* L1 frames. A socket can split a frame across
 *    reads and a GATT notify cannot, so reassembly is the transport's job --
 *    the parser in the sender assumes every chunk it sees ends on a boundary.
 */
interface NaviTransport {

    /** Largest single write in bytes. GATT: ATT payload; SPP: the frame size
     *  the device accepts per RFCOMM send. */
    val maxPayload: Int

    /** Complete L1 frames, inbound. */
    var onData: ((ByteArray) -> Unit)?

    /** Can bytes flow right now? False while disconnected, connecting, or when
     *  the peer has not enabled notifications yet. */
    fun isLinkUp(): Boolean

    /** Bring the link up if it is not already. Suspending: the SPP socket
     *  connect blocks for as long as the page/scan handshake takes. */
    suspend fun open(): Boolean

    /** Hand one L1 frame to the transport. */
    suspend fun write(bytes: ByteArray): Boolean

    /** Ask for the highest throughput the link can give (no-op on SPP: the
     *  classic link has no connection interval to negotiate). */
    fun requestHighThroughput() {}

    /** Release transport resources. Must not tear down a link that outlives
     *  the sender (e.g. the BLE connection itself). */
    fun close()
}

/**
 * GATT carrier: the link is established by [VehicleBleManager], so [open] only
 * reports whether the private service is ready.
 */
class NaviBleTransport : NaviTransport {

    override val maxPayload: Int
        get() = VehicleBleManager.attPayload

    override var onData: ((ByteArray) -> Unit)? = null
        set(value) {
            field = value
            // The manager delivers raw notify payloads; the UUID tag was only
            // ever used for logging downstream, so drop it here.
            VehicleBleManager.onNaviNotify = value?.let { cb -> { _, bytes -> cb(bytes) } }
        }

    override fun isLinkUp(): Boolean = VehicleBleManager.isNaviReady

    override suspend fun open(): Boolean = VehicleBleManager.isNaviReady

    override suspend fun write(bytes: ByteArray): Boolean = VehicleBleManager.writeCtrl(bytes)

    override fun requestHighThroughput() = VehicleBleManager.requestHighThroughput()

    override fun close() {
        // Do not disconnect: the meter link is shared with the rest of the app.
        VehicleBleManager.onNaviNotify = null
    }
}

/**
 * Which carrier the projection asks for first.
 *
 * Bring-up switch, not a user setting: true means "try SPP, drop to BLE if the
 * socket cannot be opened", so the app keeps working on builds where the
 * Classic link is not available yet.
 */
object NaviLinkPreference {
    @Volatile
    var preferSpp: Boolean = true
}

/**
 * Tries [preferred] and falls back to [fallback] when it cannot be opened.
 *
 * Only one carrier is ever active: the device arbitrates on its side too (SPP
 * wins while it is up), so sending on both would feed two byte streams into one
 * protocol parser.
 */
class NaviFallbackTransport(
    private val preferred: NaviTransport,
    private val fallback: NaviTransport,
) : NaviTransport {

    /**
     * Starts on [preferred] on purpose: [isLinkUp] then reports "no link yet",
     * which is what makes the sender call [open] and actually try SPP. Pointing
     * it at the fallback here would make a ready BLE link look like success and
     * silently skip the Classic attempt.
     */
    @Volatile private var active: NaviTransport = preferred
    private var callback: ((ByteArray) -> Unit)? = null

    override val maxPayload: Int
        get() = active.maxPayload

    override var onData: ((ByteArray) -> Unit)?
        get() = callback
        set(value) {
            callback = value
            // Wire both, so a switch of carrier does not have to re-subscribe.
            preferred.onData = value
            fallback.onData = value
        }

    override fun isLinkUp(): Boolean = active.isLinkUp()

    override suspend fun open(): Boolean {
        if (preferred.isLinkUp() || preferred.open()) {
            active = preferred
            return true
        }
        active = fallback
        return fallback.open()
    }

    override suspend fun write(bytes: ByteArray): Boolean = active.write(bytes)

    override fun requestHighThroughput() = active.requestHighThroughput()

    override fun close() {
        preferred.close()
        fallback.close()
    }
}
