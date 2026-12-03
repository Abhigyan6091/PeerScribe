package org.peerscribe.mobile

import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCallback
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.content.Context
import android.os.Build
import android.os.Handler
import android.util.Log
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * BLE GATT data link: moves opaque frames between two PeerScribe phones.
 *
 * Server side (this phone accepts requests):
 *   REQUEST  characteristic 0x5055 (write)          <- remote client writes request frames
 *   RESPONSE characteristic 0x5056 (notify + CCCD)  -> response frames sent as notifications
 * Client side (this phone sends requests):
 *   connect (LE transport) -> request MTU 517 -> discover -> enable notifications -> ready
 *   frames written one at a time (write with response), responses arrive as notifications.
 *
 * Framing, reassembly, request/response matching and all security live in Dart
 * (ble_framing.dart / ble_link.dart / lan_sync_service.dart). Nothing here inspects payloads.
 */
class BleLinkBridge(
    private val context: Context,
    private val bluetoothManager: BluetoothManager?,
    private val channel: MethodChannel,
    private val main: Handler,
) {
    companion object {
        private const val TAG = "PeerScribeLink"
        val SERVICE_UUID: UUID = UUID.fromString("00005053-0000-1000-8000-00805F9B34FB")
        val REQUEST_UUID: UUID = UUID.fromString("00005055-0000-1000-8000-00805F9B34FB")
        val RESPONSE_UUID: UUID = UUID.fromString("00005056-0000-1000-8000-00805F9B34FB")
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
        private const val MAX_ATT_VALUE = 512
        private const val CLIENT_IDLE_MS = 90_000L
        private const val MAX_CONNECT_ATTEMPTS = 3
        private const val RETRY_DELAY_MS = 700L
    }

    /** Replies to a Flutter result at most once (native callbacks can race with timeouts). */
    private class Once(private val r: MethodChannel.Result) {
        private var done = false
        fun ok(v: Any?) { if (!done) { done = true; r.success(v) } }
        fun err(code: String, msg: String?) { if (!done) { done = true; r.error(code, msg, null) } }
    }

    // ------------------------------------------------------------------ server side

    var server: BluetoothGattServer? = null
    private var responseChar: BluetoothGattCharacteristic? = null
    private val serverMtu = ConcurrentHashMap<String, Int>()
    private val subscribed = ConcurrentHashMap.newKeySet<String>()
    private val devices = ConcurrentHashMap<String, BluetoothDevice>()

    private data class OutFrame(val device: String, val data: ByteArray, val result: Once?)
    private val notifyQueue = ArrayDeque<OutFrame>()
    private var notifying = false

    fun addServerCharacteristics(service: BluetoothGattService) {
        val req = BluetoothGattCharacteristic(
            REQUEST_UUID,
            BluetoothGattCharacteristic.PROPERTY_WRITE,
            BluetoothGattCharacteristic.PERMISSION_WRITE
        )
        val resp = BluetoothGattCharacteristic(
            RESPONSE_UUID,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY,
            BluetoothGattCharacteristic.PERMISSION_READ
        )
        resp.addDescriptor(
            BluetoothGattDescriptor(CCCD_UUID, BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE)
        )
        service.addCharacteristic(req)
        service.addCharacteristic(resp)
        responseChar = resp
    }

    fun onServerConnectionStateChange(device: BluetoothDevice, newState: Int) {
        if (newState == BluetoothProfile.STATE_DISCONNECTED) {
            serverMtu.remove(device.address)
            subscribed.remove(device.address)
            synchronized(notifyQueue) {
                val it = notifyQueue.iterator()
                while (it.hasNext()) {
                    val f = it.next()
                    if (f.device == device.address) {
                        f.result?.err("DISCONNECTED", "Client disconnected")
                        it.remove()
                    }
                }
            }
        } else if (newState == BluetoothProfile.STATE_CONNECTED) {
            devices[device.address] = device
        }
    }

    fun onServerMtuChanged(device: BluetoothDevice, mtu: Int) {
        serverMtu[device.address] = mtu
    }

    /** Returns true if handled. */
    fun onServerWrite(
        device: BluetoothDevice, requestId: Int, characteristic: BluetoothGattCharacteristic?,
        responseNeeded: Boolean, offset: Int, value: ByteArray?
    ): Boolean {
        if (characteristic?.uuid != REQUEST_UUID) return false
        devices[device.address] = device
        try {
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, null)
        } catch (_: SecurityException) {}
        val data = value ?: return true
        val att = minOf(MAX_ATT_VALUE, (serverMtu[device.address] ?: 23) - 3)
        main.post {
            channel.invokeMethod("onServerFrame", mapOf("device" to device.address, "att" to att, "data" to data))
        }
        return true
    }

    fun onServerDescriptorWrite(
        device: BluetoothDevice, requestId: Int, descriptor: BluetoothGattDescriptor?,
        responseNeeded: Boolean, offset: Int, value: ByteArray?
    ): Boolean {
        if (descriptor?.uuid != CCCD_UUID) return false
        if (value != null && value.isNotEmpty() && value[0].toInt() != 0) subscribed.add(device.address)
        else subscribed.remove(device.address)
        try {
            if (responseNeeded) server?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, null)
        } catch (_: SecurityException) {}
        return true
    }

    fun onServerNotificationSent(device: BluetoothDevice, status: Int) {
        synchronized(notifyQueue) { notifying = false }
        if (status != BluetoothGatt.GATT_SUCCESS) Log.w(TAG, "notification status $status")
        pumpNotifications()
    }

    private fun serverSend(device: String, frames: List<ByteArray>, result: Once) {
        if (!subscribed.contains(device) || !devices.containsKey(device)) {
            result.err("NOT_SUBSCRIBED", "Remote device is not connected / subscribed")
            return
        }
        synchronized(notifyQueue) {
            frames.forEachIndexed { i, f ->
                notifyQueue.add(OutFrame(device, f, if (i == frames.lastIndex) result else null))
            }
        }
        pumpNotifications()
    }

    @Suppress("DEPRECATION")
    private fun pumpNotifications() {
        val next: OutFrame
        synchronized(notifyQueue) {
            if (notifying || notifyQueue.isEmpty()) return
            next = notifyQueue.poll() ?: return
            notifying = true
        }
        val dev = devices[next.device]
        val ch = responseChar
        val srv = server
        if (dev == null || ch == null || srv == null) {
            synchronized(notifyQueue) { notifying = false }
            next.result?.err("NO_SERVER", "GATT server unavailable")
            main.post { pumpNotifications() }
            return
        }
        val ok = try {
            if (Build.VERSION.SDK_INT >= 33) {
                srv.notifyCharacteristicChanged(dev, ch, false, next.data) == BluetoothGatt.GATT_SUCCESS
            } else {
                ch.value = next.data
                srv.notifyCharacteristicChanged(dev, ch, false)
            }
        } catch (_: SecurityException) { false }
        if (!ok) {
            synchronized(notifyQueue) { notifying = false }
            next.result?.err("NOTIFY_FAILED", "Notification could not be queued")
            // Retry shortly: the stack may be busy.
            main.postDelayed({ pumpNotifications() }, 30)
            return
        }
        next.result?.ok(true) // last frame of a message handed to the stack
    }

    // ------------------------------------------------------------------ client side

    private inner class Client(val address: String, val device: BluetoothDevice) {
        var gatt: BluetoothGatt? = null
        /** Connection attempts so far; Android often fails the first one (status 133). */
        var attempts = 0
        var att = 20
        var ready = false
        var connect: Once? = null
        var reqChar: BluetoothGattCharacteristic? = null
        val queue = ArrayDeque<ByteArray>()
        var send: Once? = null
        val idle = Runnable { close("idle") }

        fun touch() {
            main.removeCallbacks(idle)
            main.postDelayed(idle, CLIENT_IDLE_MS)
        }

        val callback = object : BluetoothGattCallback() {
            override fun onConnectionStateChange(g: BluetoothGatt, status: Int, newState: Int) {
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    try {
                        if (!g.requestMtu(517)) g.discoverServices()
                    } catch (_: SecurityException) { close("permission") }
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED || status != BluetoothGatt.GATT_SUCCESS) {
                    if (!ready && connect != null && attempts < MAX_CONNECT_ATTEMPTS) {
                        // Not connected yet: free this GATT client and try again shortly.
                        try { g.close() } catch (_: Exception) {}
                        if (gatt === g) gatt = null
                        main.postDelayed({ if (clients[address] === this@Client && !ready) startGatt(this@Client) }, RETRY_DELAY_MS)
                    } else {
                        close("disconnected ($status)")
                    }
                }
            }

            override fun onMtuChanged(g: BluetoothGatt, mtu: Int, status: Int) {
                if (status == BluetoothGatt.GATT_SUCCESS) att = minOf(MAX_ATT_VALUE, mtu - 3)
                try { g.discoverServices() } catch (_: SecurityException) { close("permission") }
            }

            @Suppress("DEPRECATION")
            override fun onServicesDiscovered(g: BluetoothGatt, status: Int) {
                val svc = g.getService(SERVICE_UUID)
                val req = svc?.getCharacteristic(REQUEST_UUID)
                val resp = svc?.getCharacteristic(RESPONSE_UUID)
                val cccd = resp?.getDescriptor(CCCD_UUID)
                if (status != BluetoothGatt.GATT_SUCCESS || req == null || resp == null || cccd == null) {
                    close("PeerScribe data service not found on device")
                    return
                }
                reqChar = req
                try {
                    g.setCharacteristicNotification(resp, true)
                    val enable = BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                    if (Build.VERSION.SDK_INT >= 33) {
                        g.writeDescriptor(cccd, enable)
                    } else {
                        cccd.value = enable
                        g.writeDescriptor(cccd)
                    }
                } catch (_: SecurityException) { close("permission") }
            }

            override fun onDescriptorWrite(g: BluetoothGatt, d: BluetoothGattDescriptor, status: Int) {
                if (d.uuid != CCCD_UUID) return
                if (status == BluetoothGatt.GATT_SUCCESS) {
                    ready = true
                    touch()
                    connect?.ok(att)
                    connect = null
                } else {
                    close("subscribe failed ($status)")
                }
            }

            override fun onCharacteristicWrite(g: BluetoothGatt, c: BluetoothGattCharacteristic, status: Int) {
                if (c.uuid != REQUEST_UUID) return
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    synchronized(queue) { queue.clear() }
                    send?.err("WRITE_FAILED", "Write failed ($status)")
                    send = null
                    return
                }
                writeNext()
            }

            @Deprecated("API < 33")
            @Suppress("DEPRECATION")
            override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic) {
                if (Build.VERSION.SDK_INT >= 33) return // delivered by the overload below
                deliver(c.uuid, c.value)
            }

            override fun onCharacteristicChanged(g: BluetoothGatt, c: BluetoothGattCharacteristic, value: ByteArray) {
                deliver(c.uuid, value)
            }
        }

        fun deliver(uuid: UUID, value: ByteArray?) {
            if (uuid != RESPONSE_UUID || value == null) return
            touch()
            main.post { channel.invokeMethod("onClientFrame", mapOf("address" to address, "data" to value)) }
        }

        @Suppress("DEPRECATION")
        fun writeNext() {
            val g = gatt
            val ch = reqChar
            val frame = synchronized(queue) { queue.poll() }
            if (frame == null) {
                send?.ok(true)
                send = null
                return
            }
            if (g == null || ch == null) {
                send?.err("NOT_CONNECTED", "Not connected"); send = null; return
            }
            touch()
            val ok = try {
                if (Build.VERSION.SDK_INT >= 33) {
                    g.writeCharacteristic(ch, frame, BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT) == BluetoothGatt.GATT_SUCCESS
                } else {
                    ch.writeType = BluetoothGattCharacteristic.WRITE_TYPE_DEFAULT
                    ch.value = frame
                    g.writeCharacteristic(ch)
                }
            } catch (_: SecurityException) { false }
            if (!ok) {
                // The stack can be momentarily busy; retry this frame once after a short delay.
                synchronized(queue) { queue.addFirst(frame) }
                main.postDelayed({ retryOnce() }, 50)
            }
        }

        private var retried = 0
        @Suppress("DEPRECATION")
        fun retryOnce() {
            if (++retried > 20) {
                retried = 0
                synchronized(queue) { queue.clear() }
                send?.err("WRITE_FAILED", "Write could not be queued"); send = null
                return
            }
            writeNext()
        }

        fun close(reason: String) {
            main.removeCallbacks(idle)
            val wasKnown = clients.remove(address) != null
            ready = false
            connect?.err("CONNECT_FAILED", reason); connect = null
            send?.err("DISCONNECTED", reason); send = null
            try { gatt?.disconnect(); gatt?.close() } catch (_: Exception) {}
            gatt = null
            if (wasKnown) main.post { channel.invokeMethod("onClientDisconnected", mapOf("address" to address)) }
        }
    }

    private val clients = ConcurrentHashMap<String, Client>()

    fun isClientConnected(address: String): Boolean = clients[address]?.ready == true

    private fun clientConnect(address: String, result: Once) {
        val existing = clients[address]
        if (existing != null && existing.ready) { existing.touch(); result.ok(existing.att); return }
        existing?.close("reconnect")
        val adapter = bluetoothManager?.adapter ?: run { result.err("UNSUPPORTED", "No Bluetooth"); return }
        val device = try { adapter.getRemoteDevice(address) } catch (e: Exception) {
            result.err("BAD_ADDRESS", e.javaClass.simpleName); return
        }
        val c = Client(address, device)
        c.connect = result
        clients[address] = c
        startGatt(c)
        // Give up if the link is not ready in 15 s (covers the retries too).
        main.postDelayed({ if (clients[address] === c && !c.ready) c.close("connect timeout") }, 15_000)
    }

    private fun startGatt(c: Client) {
        c.attempts++
        try {
            c.gatt = if (Build.VERSION.SDK_INT >= 23) {
                c.device.connectGatt(context, false, c.callback, BluetoothDevice.TRANSPORT_LE)
            } else {
                c.device.connectGatt(context, false, c.callback)
            }
            if (c.gatt == null) c.close("connectGatt returned null")
        } catch (se: SecurityException) {
            c.close("Bluetooth permission not granted")
        }
    }

    private fun clientSend(address: String, frames: List<ByteArray>, result: Once) {
        val c = clients[address]
        if (c == null || !c.ready) { result.err("NOT_CONNECTED", "Not connected"); return }
        if (c.send != null) { result.err("BUSY", "A send is already in progress"); return }
        synchronized(c.queue) { frames.forEach { c.queue.add(it) } }
        c.send = result
        c.writeNext()
    }

    // ------------------------------------------------------------------ channel

    fun handle(call: MethodCall, result: MethodChannel.Result) {
        val once = Once(result)
        when (call.method) {
            "connect" -> clientConnect(call.argument<String>("address") ?: return once.err("ARG", "address"), once)
            "clientSend" -> clientSend(
                call.argument<String>("address") ?: return once.err("ARG", "address"),
                call.argument<List<ByteArray>>("frames") ?: emptyList(), once
            )
            "disconnect" -> { clients[call.argument<String>("address") ?: ""]?.close("requested"); once.ok(true) }
            "serverSend" -> serverSend(
                call.argument<String>("device") ?: return once.err("ARG", "device"),
                call.argument<List<ByteArray>>("frames") ?: emptyList(), once
            )
            else -> result.notImplemented()
        }
    }

    fun shutdown() {
        clients.values.toList().forEach { it.close("shutdown") }
        synchronized(notifyQueue) { notifyQueue.clear(); notifying = false }
        subscribed.clear()
        devices.clear()
    }
}
