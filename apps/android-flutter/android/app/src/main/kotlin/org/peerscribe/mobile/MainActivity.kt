package org.peerscribe.mobile

import android.Manifest
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.bluetooth.le.BluetoothLeScanner
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanFilter
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.nio.charset.StandardCharsets
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Native bridges for PeerScribe.
 *
 *  - com.peerscribe.mesh/ble      BLE beacon advertise / scan / GATT read (discovery only)
 *  - com.peerscribe.mesh/location single on-demand location fix
 *  - com.peerscribe.mesh/net      Wi-Fi multicast lock, SDK level
 *  - com.peerscribe.mesh/service  start/stop the sync foreground service
 *
 * No clinical data passes through this file and nothing here is logged with payloads.
 */
class MainActivity : FlutterActivity() {
    companion object {
        private const val TAG = "PeerScribeNative"
        private const val BLE_CHANNEL = "com.peerscribe.mesh/ble"
        private const val LOCATION_CHANNEL = "com.peerscribe.mesh/location"
        private const val NET_CHANNEL = "com.peerscribe.mesh/net"
        private const val SERVICE_CHANNEL = "com.peerscribe.mesh/service"
        private const val LINK_CHANNEL = "com.peerscribe.mesh/blelink"
        private val CHARACTERISTIC_UUID: UUID = UUID.fromString("00005054-0000-1000-8000-00805F9B34FB")
        private const val MAX_BEACON_BYTES = 512
    }

    private var bleChannel: MethodChannel? = null
    private var link: BleLinkBridge? = null

    private var bluetoothManager: BluetoothManager? = null
    private val bluetoothAdapter: BluetoothAdapter? get() = bluetoothManager?.adapter
    private var advertiser: BluetoothLeAdvertiser? = null
    private var scanner: BluetoothLeScanner? = null
    private var gattServer: BluetoothGattServer? = null
    private var advertiseCallback: AdvertiseCallback? = null
    private var scanCallback: ScanCallback? = null
    @Volatile private var currentPayload: ByteArray = ByteArray(0)
    private val processedPeers = ConcurrentHashMap<String, Long>()
    private val mainHandler = Handler(Looper.getMainLooper())

    private var locationManager: LocationManager? = null
    private var multicastLock: WifiManager.MulticastLock? = null

    private val adapterReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != BluetoothAdapter.ACTION_STATE_CHANGED) return
            val state = intent.getIntExtra(BluetoothAdapter.EXTRA_STATE, BluetoothAdapter.ERROR)
            val label = when (state) {
                BluetoothAdapter.STATE_ON -> "ON"
                BluetoothAdapter.STATE_OFF -> "OFF"
                else -> return
            }
            if (state == BluetoothAdapter.STATE_OFF) {
                // Callbacks are invalid once the adapter is off; forget them so a restart works.
                advertiseCallback = null
                scanCallback = null
                gattServer = null
            }
            mainHandler.post { bleChannel?.invokeMethod("onAdapterStateChanged", label) }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        bluetoothManager = getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        locationManager = getSystemService(Context.LOCATION_SERVICE) as? LocationManager
        registerReceiver(adapterReceiver, IntentFilter(BluetoothAdapter.ACTION_STATE_CHANGED))

        bleChannel = MethodChannel(messenger, BLE_CHANNEL).also { ch ->
            ch.setMethodCallHandler { call, result ->
                when (call.method) {
                    "startAdvertising" -> startAdvertising(
                        call.argument<String>("serviceUuid") ?: "00005053-0000-1000-8000-00805F9B34FB",
                        call.argument<String>("payload") ?: "{}",
                        result
                    )
                    "stopAdvertising" -> { stopAdvertising(); result.success(true) }
                    "startScanning" -> startScanning(
                        call.argument<String>("serviceUuid") ?: "00005053-0000-1000-8000-00805F9B34FB",
                        result
                    )
                    "stopScanning" -> { stopScanning(); result.success(true) }
                    else -> result.notImplemented()
                }
            }
        }

        MethodChannel(messenger, LOCATION_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "getCurrentLocation" -> getCurrentLocation(
                    (call.argument<Number>("timeoutMs") ?: 20000).toLong(),
                    (call.argument<Number>("maxAgeMs") ?: 120000).toLong(),
                    result
                )
                else -> result.notImplemented()
            }
        }

        MethodChannel(messenger, NET_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "acquireMulticastLock" -> result.success(acquireMulticastLock())
                "releaseMulticastLock" -> { releaseMulticastLock(); result.success(true) }
                "getSdkInt" -> result.success(Build.VERSION.SDK_INT)
                else -> result.notImplemented()
            }
        }

        val linkChannel = MethodChannel(messenger, LINK_CHANNEL)
        link = BleLinkBridge(applicationContext, bluetoothManager, linkChannel, mainHandler).also { bridge ->
            linkChannel.setMethodCallHandler { call, result -> bridge.handle(call, result) }
        }

        MethodChannel(messenger, SERVICE_CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "startForeground" -> result.success(MeshForegroundService.start(this))
                "stopForeground" -> { MeshForegroundService.stop(this); result.success(true) }
                else -> result.notImplemented()
            }
        }
    }

    // ---------------------------------------------------------------- permissions

    private fun hasPermission(p: String) = ContextCompat.checkSelfPermission(this, p) == PackageManager.PERMISSION_GRANTED

    private fun hasBlePermissions(needAdvertise: Boolean): Boolean =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            hasPermission(Manifest.permission.BLUETOOTH_SCAN) &&
                hasPermission(Manifest.permission.BLUETOOTH_CONNECT) &&
                (!needAdvertise || hasPermission(Manifest.permission.BLUETOOTH_ADVERTISE))
        } else {
            needAdvertise || hasPermission(Manifest.permission.ACCESS_FINE_LOCATION)
        }

    private fun bleState(needAdvertise: Boolean): String? {
        val adapter = bluetoothAdapter ?: return "UNSUPPORTED"
        if (!hasBlePermissions(needAdvertise)) return "PERMISSION_DENIED"
        return try {
            if (!adapter.isEnabled) "BLUETOOTH_OFF" else null
        } catch (se: SecurityException) {
            "PERMISSION_DENIED"
        }
    }

    // ---------------------------------------------------------------- BLE advertise + GATT

    private fun startAdvertising(serviceUuidStr: String, payload: String, result: MethodChannel.Result) {
        bleState(true)?.let { result.success(it); return }
        val bytes = payload.toByteArray(StandardCharsets.UTF_8)
        if (bytes.size > MAX_BEACON_BYTES) { result.success("UNSUPPORTED"); return }
        try {
            stopAdvertising()
            currentPayload = bytes
            val serviceUuid = UUID.fromString(serviceUuidStr)
            setupGattServer(serviceUuid)
            advertiser = bluetoothAdapter?.bluetoothLeAdvertiser
            if (advertiser == null) { result.success("UNSUPPORTED"); return }

            val settings = AdvertiseSettings.Builder()
                .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                .setConnectable(true)
                .setTimeout(0)
                .build()
            val data = AdvertiseData.Builder()
                .setIncludeDeviceName(false)
                .addServiceUuid(ParcelUuid(serviceUuid))
                .build()

            var replied = false
            val cb = object : AdvertiseCallback() {
                override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
                    if (!replied) { replied = true; mainHandler.post { result.success("STARTED") } }
                }
                override fun onStartFailure(errorCode: Int) {
                    Log.w(TAG, "BLE advertise failed: $errorCode")
                    advertiseCallback = null
                    if (!replied) { replied = true; mainHandler.post { result.success("UNAVAILABLE") } }
                }
            }
            advertiseCallback = cb
            advertiser?.startAdvertising(settings, data, cb)
        } catch (se: SecurityException) {
            result.success("PERMISSION_DENIED")
        } catch (e: Exception) {
            Log.w(TAG, "BLE advertise error: ${e.javaClass.simpleName}")
            result.success("UNAVAILABLE")
        }
    }

    private fun setupGattServer(serviceUuid: UUID) {
        try {
            gattServer?.close()
            val server = bluetoothManager?.openGattServer(this, object : BluetoothGattServerCallback() {
                override fun onCharacteristicReadRequest(
                    device: BluetoothDevice?, requestId: Int, offset: Int, characteristic: BluetoothGattCharacteristic?
                ) {
                    if (characteristic?.uuid != CHARACTERISTIC_UUID) return
                    val full = currentPayload
                    val chunk = if (offset < full.size) full.copyOfRange(offset, full.size) else ByteArray(0)
                    try {
                        gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, chunk)
                    } catch (_: SecurityException) {}
                }

                // --- data link (BleLinkBridge) ---
                override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
                    link?.onServerConnectionStateChange(device, newState)
                }

                override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
                    link?.onServerMtuChanged(device, mtu)
                }

                override fun onCharacteristicWriteRequest(
                    device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic?,
                    preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?
                ) {
                    val handled = link?.onServerWrite(device, requestId, characteristic, responseNeeded, offset, value) == true
                    if (!handled && responseNeeded) {
                        try {
                            gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, offset, null)
                        } catch (_: SecurityException) {}
                    }
                }

                override fun onDescriptorWriteRequest(
                    device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor?,
                    preparedWrite: Boolean, responseNeeded: Boolean, offset: Int, value: ByteArray?
                ) {
                    val handled = link?.onServerDescriptorWrite(device, requestId, descriptor, responseNeeded, offset, value) == true
                    if (!handled && responseNeeded) {
                        try {
                            gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED, offset, null)
                        } catch (_: SecurityException) {}
                    }
                }

                override fun onNotificationSent(device: BluetoothDevice, status: Int) {
                    link?.onServerNotificationSent(device, status)
                }
            })
            val service = BluetoothGattService(serviceUuid, BluetoothGattService.SERVICE_TYPE_PRIMARY)
            service.addCharacteristic(
                BluetoothGattCharacteristic(
                    CHARACTERISTIC_UUID,
                    BluetoothGattCharacteristic.PROPERTY_READ,
                    BluetoothGattCharacteristic.PERMISSION_READ
                )
            )
            link?.addServerCharacteristics(service)
            server?.addService(service)
            gattServer = server
            link?.server = server
        } catch (_: SecurityException) {
        } catch (e: Exception) {
            Log.w(TAG, "GATT server error: ${e.javaClass.simpleName}")
        }
    }

    private fun stopAdvertising() {
        try {
            advertiseCallback?.let { advertiser?.stopAdvertising(it) }
        } catch (_: Exception) {}
        advertiseCallback = null
        try { gattServer?.close() } catch (_: Exception) {}
        gattServer = null
    }

    // ---------------------------------------------------------------- BLE scan + GATT read

    private fun startScanning(serviceUuidStr: String, result: MethodChannel.Result) {
        bleState(false)?.let { result.success(it); return }
        try {
            stopScanning()
            scanner = bluetoothAdapter?.bluetoothLeScanner
            if (scanner == null) { result.success("UNSUPPORTED"); return }
            val filter = ScanFilter.Builder().setServiceUuid(ParcelUuid(UUID.fromString(serviceUuidStr))).build()
            val settings = ScanSettings.Builder().setScanMode(ScanSettings.SCAN_MODE_BALANCED).build()
            val cb = object : ScanCallback() {
                override fun onScanResult(callbackType: Int, scanResult: ScanResult?) {
                    val device = scanResult?.device ?: return
                    val now = System.currentTimeMillis()
                    val last = processedPeers[device.address] ?: 0L
                    if (now - last < 15000L) return // at most one GATT read per device / 15 s
                    processedPeers[device.address] = now
                    // While a data link to this device is open, its beacon is already known.
                    if (link?.isClientConnected(device.address) == true) return
                    readBeacon(device, scanResult.rssi)
                }
                override fun onScanFailed(errorCode: Int) {
                    Log.w(TAG, "BLE scan failed: $errorCode")
                    scanCallback = null
                }
            }
            scanCallback = cb
            scanner?.startScan(listOf(filter), settings, cb)
            result.success("STARTED")
        } catch (se: SecurityException) {
            result.success("PERMISSION_DENIED")
        } catch (e: Exception) {
            Log.w(TAG, "BLE scan error: ${e.javaClass.simpleName}")
            result.success("UNAVAILABLE")
        }
    }

    private fun readBeacon(device: BluetoothDevice, rssi: Int) {
        try {
            val cb = object : BluetoothGattCallback() {
                override fun onConnectionStateChange(gatt: BluetoothGatt?, status: Int, newState: Int) {
                    try {
                        if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                            gatt?.discoverServices()
                        } else {
                            gatt?.close()
                        }
                    } catch (_: SecurityException) { gatt?.close() }
                }
                override fun onServicesDiscovered(gatt: BluetoothGatt?, status: Int) {
                    val ch = gatt?.services?.flatMap { it.characteristics }?.find { it.uuid == CHARACTERISTIC_UUID }
                    try {
                        if (status != BluetoothGatt.GATT_SUCCESS || ch == null || gatt.readCharacteristic(ch) != true) gatt?.close()
                    } catch (_: SecurityException) { gatt?.close() }
                }
                @Deprecated("API < 33 path")
                override fun onCharacteristicRead(gatt: BluetoothGatt?, characteristic: BluetoothGattCharacteristic?, status: Int) {
                    @Suppress("DEPRECATION")
                    val value = characteristic?.value
                    deliver(gatt, value, status)
                }
                override fun onCharacteristicRead(gatt: BluetoothGatt, characteristic: BluetoothGattCharacteristic, value: ByteArray, status: Int) {
                    deliver(gatt, value, status)
                }
                private fun deliver(gatt: BluetoothGatt?, value: ByteArray?, status: Int) {
                    if (status == BluetoothGatt.GATT_SUCCESS && value != null && value.isNotEmpty() && value.size <= MAX_BEACON_BYTES) {
                        val text = String(value, StandardCharsets.UTF_8)
                        mainHandler.post {
                            bleChannel?.invokeMethod(
                                "onDeviceDiscovered",
                                mapOf("payload" to text, "rssi" to rssi, "device" to device.address)
                            )
                        }
                    }
                    try { gatt?.disconnect(); gatt?.close() } catch (_: Exception) {}
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                device.connectGatt(this, false, cb, BluetoothDevice.TRANSPORT_LE)
            } else {
                device.connectGatt(this, false, cb)
            }
        } catch (_: SecurityException) {
        } catch (e: Exception) {
            Log.w(TAG, "GATT read error: ${e.javaClass.simpleName}")
        }
    }

    private fun stopScanning() {
        try {
            scanCallback?.let { scanner?.stopScan(it) }
        } catch (_: Exception) {}
        scanCallback = null
        processedPeers.clear()
    }

    // ---------------------------------------------------------------- location

    private fun getCurrentLocation(timeoutMs: Long, maxAgeMs: Long, result: MethodChannel.Result) {
        val lm = locationManager ?: run { result.success(mapOf("status" to "UNAVAILABLE")); return }
        if (!hasPermission(Manifest.permission.ACCESS_FINE_LOCATION) && !hasPermission(Manifest.permission.ACCESS_COARSE_LOCATION)) {
            result.success(mapOf("status" to "PERMISSION_DENIED")); return
        }
        val providers = listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)
            .filter { runCatching { lm.isProviderEnabled(it) }.getOrDefault(false) }
        if (providers.isEmpty()) { result.success(mapOf("status" to "PROVIDER_DISABLED")); return }

        fun toMap(loc: Location) = mapOf(
            "status" to "OK",
            "latitude" to loc.latitude,
            "longitude" to loc.longitude,
            "altitude" to if (loc.hasAltitude()) loc.altitude else null,
            "accuracy" to if (loc.hasAccuracy()) loc.accuracy.toDouble() else null,
            "speed" to if (loc.hasSpeed()) loc.speed.toDouble() else null,
            "timestamp" to loc.time,
            "provider" to (loc.provider ?: "unknown")
        )

        try {
            val recent = providers.mapNotNull { runCatching { lm.getLastKnownLocation(it) }.getOrNull() }
                .filter { System.currentTimeMillis() - it.time <= maxAgeMs }
                .minByOrNull { if (it.hasAccuracy()) it.accuracy else Float.MAX_VALUE }
            if (recent != null) { result.success(toMap(recent)); return }

            var done = false
            lateinit var listener: LocationListener
            val timeout = Runnable {
                if (!done) {
                    done = true
                    runCatching { lm.removeUpdates(listener) }
                    result.success(mapOf("status" to "TIMEOUT"))
                }
            }
            listener = object : LocationListener {
                override fun onLocationChanged(location: Location) {
                    if (done) return
                    done = true
                    mainHandler.removeCallbacks(timeout)
                    runCatching { lm.removeUpdates(this) }
                    result.success(toMap(location))
                }
                override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
                override fun onProviderEnabled(provider: String) {}
                override fun onProviderDisabled(provider: String) {}
            }
            for (p in providers) lm.requestLocationUpdates(p, 0L, 0f, listener, Looper.getMainLooper())
            mainHandler.postDelayed(timeout, timeoutMs)
        } catch (se: SecurityException) {
            result.success(mapOf("status" to "PERMISSION_DENIED"))
        } catch (e: Exception) {
            result.success(mapOf("status" to "UNAVAILABLE"))
        }
    }

    // ---------------------------------------------------------------- Wi-Fi multicast

    private fun acquireMulticastLock(): Boolean {
        return try {
            if (multicastLock?.isHeld == true) return true
            val wifi = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return false
            multicastLock = wifi.createMulticastLock("peerscribe-discovery").apply {
                setReferenceCounted(false)
                acquire()
            }
            true
        } catch (e: Exception) {
            false
        }
    }

    private fun releaseMulticastLock() {
        try { if (multicastLock?.isHeld == true) multicastLock?.release() } catch (_: Exception) {}
        multicastLock = null
    }

    override fun onDestroy() {
        link?.shutdown()
        stopAdvertising()
        stopScanning()
        releaseMulticastLock()
        runCatching { unregisterReceiver(adapterReceiver) }
        super.onDestroy()
    }
}
