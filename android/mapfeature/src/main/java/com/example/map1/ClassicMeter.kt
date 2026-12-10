package com.example.map1

import android.Manifest
import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

/**
 * A meter reachable over Classic only.
 *
 * Phones without BLE never enter [VehicleBleManager], so the address chosen on
 * the classic discovery page is remembered in [ClassicMeterStore] and
 * MapHomeActivity builds an SPP-only transport from it.
 */
data class ClassicMeter(
    val address: String,
    val name: String,
)

/** Name the meter publishes in its classic EIR (GAP_BR_PARAM_NAME on the device). */
const val METER_NAME_PREFIX = "HMI"

/**
 * True when the entry looks like the projection meter rather than a headset,
 * a car kit or another phone. Android exposes only name / RSSI / CoD for classic
 * inquiry results -- not the raw EIR -- so the name is the only reliable tag.
 */
fun ClassicMeter.isProjectionMeter(): Boolean =
    name.startsWith(METER_NAME_PREFIX, ignoreCase = true)

/**
 * Live state of the classic meter link, so the dashboard stops presenting a meter
 * that has gone away (device powered off, out of range, socket dropped).
 * Maintained by [com.example.map1.navi.NaviSppTransport] on connect and teardown.
 */
object ClassicLink {

    private val _up = MutableStateFlow(false)
    val up: StateFlow<Boolean> = _up.asStateFlow()

    fun set(value: Boolean) {
        _up.value = value
    }
}

/** Persisted classic-only meter (address + display name). */
object ClassicMeterStore {

    private const val PREFS = "classic_meter"
    private const val KEY_ADDRESS = "address"
    private const val KEY_NAME = "name"

    private fun prefs(context: Context) =
        context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun save(context: Context, address: String, name: String) {
        prefs(context).edit()
            .putString(KEY_ADDRESS, address)
            .putString(KEY_NAME, name)
            .apply()
    }

    fun clear(context: Context) {
        prefs(context).edit().clear().apply()
    }

    fun address(context: Context): String? =
        prefs(context).getString(KEY_ADDRESS, null)?.takeIf { it.isNotBlank() }

    fun name(context: Context): String? =
        prefs(context).getString(KEY_NAME, null)?.takeIf { it.isNotBlank() }
}

/**
 * Classic inquiry for the "add device" page.
 *
 * [BluetoothAdapter.startDiscovery] runs BR/EDR inquiry (some OEM stacks also
 * report LE devices through the same broadcast); only CLASSIC/DUAL devices that
 * report a name are published, because a BR/EDR-only client has nothing else to
 * identify the meter by. Callbacks are delivered on the main thread.
 */
internal class ClassicMeterScanner(context: Context) {

    private val appContext = context.applicationContext
    private val adapter: BluetoothAdapter? =
        appContext.getSystemService(BluetoothManager::class.java)?.adapter
    private val handler = Handler(Looper.getMainLooper())
    private val seen = LinkedHashMap<String, ClassicMeter>()

    private var receiver: BroadcastReceiver? = null

    var onDevices: ((List<ClassicMeter>) -> Unit)? = null
    var onScanning: ((Boolean) -> Unit)? = null

    var isScanning: Boolean = false
        private set

    /** Starts (or restarts) a classic inquiry. Returns false when it cannot start. */
    @SuppressLint("MissingPermission")
    fun start(): Boolean {
        stop()
        val bt = adapter ?: return false
        if (!bt.isEnabled) return false
        if (!hasScanPermission()) return false

        synchronized(seen) { seen.clear() }
        publish()

        val filter = IntentFilter().apply {
            addAction(BluetoothDevice.ACTION_FOUND)
            addAction(BluetoothAdapter.ACTION_DISCOVERY_FINISHED)
        }
        val scanReceiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context, intent: Intent) {
                when (intent.action) {
                    BluetoothDevice.ACTION_FOUND -> onFound(intent)
                    BluetoothAdapter.ACTION_DISCOVERY_FINISHED -> setScanning(false)
                }
            }
        }

        return try {
            // EXPORTED, not NOT_EXPORTED: ACTION_FOUND is sent by the Bluetooth
            // process (uid 1002), which is neither our app nor the system uid,
            // and a NOT_EXPORTED receiver silently receives nothing.
            ContextCompat.registerReceiver(
                appContext,
                scanReceiver,
                filter,
                ContextCompat.RECEIVER_EXPORTED,
            )
            // Discovery is a single global operation: an LE scan or a previous
            // inquiry would make startDiscovery() a no-op.
            if (bt.isDiscovering) bt.cancelDiscovery()
            val started = bt.startDiscovery()
            android.util.Log.i("NaviClassic", "startDiscovery -> $started (discovering=${bt.isDiscovering})")
            if (!started) {
                runCatching { appContext.unregisterReceiver(scanReceiver) }
                false
            } else {
                receiver = scanReceiver
                setScanning(true)
                true
            }
        } catch (e: SecurityException) {
            android.util.Log.w("NaviClassic", "startDiscovery denied", e)
            false
        }
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        receiver?.let {
            runCatching { appContext.unregisterReceiver(it) }
            receiver = null
        }
        runCatching { if (adapter?.isDiscovering == true) adapter.cancelDiscovery() }
        handler.removeCallbacksAndMessages(null)
        setScanning(false)
    }

    @SuppressLint("MissingPermission", "DEPRECATION")
    private fun onFound(intent: Intent) {
        val device: BluetoothDevice = intent.getParcelableExtra(BluetoothDevice.EXTRA_DEVICE)
            ?: return
        // Classic inquiry also surfaces LE-only peers on some stacks; a BT-only
        // client can never talk to those, so drop them here.
        if (device.type == BluetoothDevice.DEVICE_TYPE_LE) return

        val name = intent.getStringExtra(BluetoothDevice.EXTRA_NAME)
            ?.trim()
            .orEmpty()
            .ifEmpty { runCatching { device.name.orEmpty() }.getOrDefault("").trim() }

        android.util.Log.i(
            "NaviClassic",
            "found ${device.address} name='$name' type=${device.type} " +
                "cod=0x${runCatching { device.bluetoothClass?.deviceClass ?: 0 }
                    .getOrDefault(0).toString(16)}",
        )

        // An inquiry response is not required to carry the EIR name, and Android
        // may not have resolved it yet. Dropping unnamed entries here is what
        // made the classic list empty even though the meter was answering.
        synchronized(seen) {
            seen[device.address] = ClassicMeter(address = device.address, name = name)
        }
        publish()
    }

    private fun publish() {
        val snapshot = synchronized(seen) {
            seen.values.sortedWith(
                compareByDescending<ClassicMeter> { it.name.contains("HMI", ignoreCase = true) }
                    .thenByDescending { it.name.isNotBlank() },
            )
        }
        onDevices?.invoke(snapshot)
    }

    private fun setScanning(value: Boolean) {
        if (isScanning == value) return
        isScanning = value
        onScanning?.invoke(value)
    }

    private fun hasScanPermission(): Boolean {
        val permissions = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            arrayOf(Manifest.permission.BLUETOOTH_SCAN, Manifest.permission.BLUETOOTH_CONNECT)
        } else {
            arrayOf(Manifest.permission.ACCESS_FINE_LOCATION)
        }
        return permissions.all {
            ContextCompat.checkSelfPermission(appContext, it) == PackageManager.PERMISSION_GRANTED
        }
    }
}
