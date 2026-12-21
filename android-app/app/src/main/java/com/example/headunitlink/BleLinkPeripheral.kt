package com.example.headunitlink

import android.annotation.SuppressLint
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.BluetoothStatusCodes
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.content.Context
import android.graphics.BitmapFactory
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

/**
 * Android advertises a GATT service; the iPhone connects as a BLE central.
 * This lets iOS scan for the service while PhoneLink is in the background.
 */
@SuppressLint("MissingPermission")
class BleLinkPeripheral(
    private val context: Context,
    private val listener: PhoneLinkClient.Listener
) {
    private companion object {
        const val TAG = "BleLinkPeripheral"
        const val FRAME_MAGIC = 0xA7
        const val FRAME_HEADER_SIZE = 7
        const val MAX_MESSAGE_BYTES = 65535
        const val MAX_ARTWORK_BYTES = 2_000_000
        const val RETRY_MS = 3_000L

        val SERVICE: UUID = UUID.fromString("7E400001-B5A3-F393-E0A9-E50E24DCCA9E")
        val GPS: UUID = UUID.fromString("7E400002-B5A3-F393-E0A9-E50E24DCCA9E")
        val TRACK: UUID = UUID.fromString("7E400003-B5A3-F393-E0A9-E50E24DCCA9E")
        val ART_META: UUID = UUID.fromString("7E400004-B5A3-F393-E0A9-E50E24DCCA9E")
        val ART_DATA: UUID = UUID.fromString("7E400005-B5A3-F393-E0A9-E50E24DCCA9E")
        val CCCD: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    }

    private data class PartialFrame(
        val transferId: Int,
        val totalBytes: Int,
        var nextIndex: Int = 0,
        val output: ByteArrayOutputStream = ByteArrayOutputStream()
    )

    private val handler = Handler(Looper.getMainLooper())
    private val btManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
    private val seqCounter = AtomicInteger(0)
    private val frameAssembler = mutableMapOf<UUID, PartialFrame>()
    private val notificationQueue = ArrayDeque<ByteArray>()

    @Volatile private var running = false
    private var gattServer: BluetoothGattServer? = null
    private var advertiserStarted = false
    private var activeDevice: BluetoothDevice? = null
    private var subscribed = false
    private var notificationInFlight = false
    private var mtu = 23
    private var currentSeq = -1
    private var pendingTrackJson: String? = null

    private var artSeq = -1
    private var artExpectedBytes = 0
    private var artExpectedChunks = 0
    private var artNextIndex = 0
    private var artWriteOffset = 0
    private var artBuffer = ByteArray(0)
    private var artSource: String? = null

    fun start() {
        if (running) return
        running = true
        openGattServer()
    }

    private fun openGattServer() {
        if (!running || gattServer != null) return
        try {
            val adapter = btManager.adapter
            if (adapter == null || !adapter.isEnabled) {
                Log.w(TAG, "Bluetooth unavailable or disabled; retrying")
                listener.onDisconnected()
                handler.postDelayed({ openGattServer() }, RETRY_MS)
                return
            }
            val server = btManager.openGattServer(context, gattCallback)
            if (server == null) {
                Log.e(TAG, "Could not open BLE GATT server")
                listener.onDisconnected()
                handler.postDelayed({ openGattServer() }, RETRY_MS)
                return
            }
            gattServer = server
            server.addService(createService())
        } catch (e: SecurityException) {
            running = false
            Log.e(TAG, "Bluetooth permission missing", e)
            listener.onDisconnected()
        }
    }

    fun stop() {
        running = false
        stopAdvertising()
        activeDevice?.let { device ->
            try {
                gattServer?.cancelConnection(device)
            } catch (_: SecurityException) {
                Log.w(TAG, "Could not cancel BLE connection")
            }
        }
        gattServer?.close()
        gattServer = null
        activeDevice = null
        subscribed = false
        notificationInFlight = false
        notificationQueue.clear()
        frameAssembler.clear()
        listener.onDisconnected()
    }

    fun sendTrack(title: String, artist: String, album: String?, durationMs: Long): Int {
        val seq = seqCounter.incrementAndGet()
        val json = JSONObject()
            .put("type", "track")
            .put("seq", seq)
            .put("title", title)
            .put("artist", artist)
            .put("album", album ?: JSONObject.NULL)
            .put("durationMs", durationMs)
            .toString()
        handler.post {
            currentSeq = seq
            pendingTrackJson = json
            queueTrackUpdate()
        }
        return seq
    }

    private fun createService(): BluetoothGattService {
        val service = BluetoothGattService(SERVICE, BluetoothGattService.SERVICE_TYPE_PRIMARY)
        val track = BluetoothGattCharacteristic(
            TRACK,
            BluetoothGattCharacteristic.PROPERTY_NOTIFY or BluetoothGattCharacteristic.PROPERTY_READ,
            BluetoothGattCharacteristic.PERMISSION_READ
        )
        track.addDescriptor(
            BluetoothGattDescriptor(
                CCCD,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE
            )
        )
        val gps = writableCharacteristic(GPS)
        val artMeta = writableCharacteristic(ART_META)
        val artData = writableCharacteristic(ART_DATA)
        service.addCharacteristic(track)
        service.addCharacteristic(gps)
        service.addCharacteristic(artMeta)
        service.addCharacteristic(artData)
        return service
    }

    private fun writableCharacteristic(uuid: UUID) = BluetoothGattCharacteristic(
        uuid,
        BluetoothGattCharacteristic.PROPERTY_WRITE or
            BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
        BluetoothGattCharacteristic.PERMISSION_WRITE
    )

    private val gattCallback = object : BluetoothGattServerCallback() {
        override fun onServiceAdded(status: Int, service: BluetoothGattService) {
            handler.post {
                if (status == BluetoothGatt.GATT_SUCCESS && running) startAdvertising()
                else Log.e(TAG, "Adding GATT service failed: $status")
            }
        }

        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            handler.post {
                if (!running) return@post
                if (newState == BluetoothProfile.STATE_CONNECTED && status == BluetoothGatt.GATT_SUCCESS) {
                    if (activeDevice != null && activeDevice != device) {
                        gattServer?.cancelConnection(device)
                        return@post
                    }
                    activeDevice = device
                    mtu = 23
                    stopAdvertising()
                    Log.i(TAG, "iPhone connected over BLE")
                } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                    if (activeDevice == device) {
                        activeDevice = null
                        subscribed = false
                        notificationInFlight = false
                        notificationQueue.clear()
                        frameAssembler.clear()
                        listener.onDisconnected()
                        Log.i(TAG, "iPhone disconnected; advertising again")
                        startAdvertising()
                    }
                }
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            handler.post {
                if (device == activeDevice) {
                    this@BleLinkPeripheral.mtu = mtu.coerceAtLeast(23)
                    Log.i(TAG, "Negotiated BLE MTU=$mtu")
                }
            }
        }

        override fun onDescriptorReadRequest(
            device: BluetoothDevice,
            requestId: Int,
            offset: Int,
            descriptor: BluetoothGattDescriptor
        ) {
            handler.post {
                val value = if (descriptor.uuid == CCCD && subscribed) {
                    BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE
                } else {
                    BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE
                }
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, offset, value)
            }
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray
        ) {
            val valid = !preparedWrite && descriptor.uuid == CCCD &&
                descriptor.characteristic.uuid == TRACK &&
                offset == 0 &&
                (value.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) ||
                    value.contentEquals(BluetoothGattDescriptor.DISABLE_NOTIFICATION_VALUE))
            if (responseNeeded) {
                gattServer?.sendResponse(
                    device, requestId,
                    if (valid) BluetoothGatt.GATT_SUCCESS else BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED,
                    0, null
                )
            }
            handler.post {
                if (!valid || device != activeDevice) return@post
                subscribed = value.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE)
                if (subscribed) {
                    listener.onConnected()
                    queueTrackUpdate()
                } else {
                    listener.onDisconnected()
                }
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray
        ) {
            handler.post {
                var status = BluetoothGatt.GATT_SUCCESS
                if (preparedWrite || offset != 0 || device != activeDevice) {
                    status = BluetoothGatt.GATT_REQUEST_NOT_SUPPORTED
                } else {
                    val complete = acceptFrame(characteristic.uuid, value)
                    if (complete != null) handleMessage(characteristic.uuid, complete)
                }
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, status, 0, null)
                }
            }
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            handler.post {
                if (device != activeDevice) return@post
                if (notificationQueue.isNotEmpty()) notificationQueue.removeFirst()
                notificationInFlight = false
                if (status != BluetoothGatt.GATT_SUCCESS) {
                    Log.w(TAG, "Track notification failed: $status")
                }
                pumpNotifications()
            }
        }
    }

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings) {
            handler.post {
                advertiserStarted = true
                Log.i(TAG, "Advertising PhoneLink GATT service")
            }
        }

        override fun onStartFailure(errorCode: Int) {
            handler.post {
                advertiserStarted = false
                Log.e(TAG, "BLE advertising failed: $errorCode")
                if (running && activeDevice == null) {
                    handler.postDelayed({ startAdvertising() }, RETRY_MS)
                }
            }
        }
    }

    private fun startAdvertising() {
        if (!running || activeDevice != null || advertiserStarted) return
        try {
            val advertiser = btManager.adapter?.bluetoothLeAdvertiser
            if (advertiser == null) {
                Log.e(TAG, "This head unit does not support BLE advertising")
                listener.onDisconnected()
                return
            }
            val settings = AdvertiseSettings.Builder()
                .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
                .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
                .setConnectable(true)
                .build()
            val data = AdvertiseData.Builder()
                .setIncludeDeviceName(false)
                .addServiceUuid(ParcelUuid(SERVICE))
                .build()
            advertiserStarted = true
            advertiser.startAdvertising(settings, data, advertiseCallback)
        } catch (e: SecurityException) {
            advertiserStarted = false
            Log.e(TAG, "BLE advertise permission missing", e)
            listener.onDisconnected()
        }
    }

    private fun stopAdvertising() {
        if (!advertiserStarted) return
        try {
            btManager.adapter?.bluetoothLeAdvertiser?.stopAdvertising(advertiseCallback)
        } catch (e: SecurityException) {
            Log.w(TAG, "Could not stop BLE advertising", e)
        } finally {
            advertiserStarted = false
        }
    }

    private fun queueTrackUpdate() {
        val json = pendingTrackJson ?: return
        if (!running || activeDevice == null || !subscribed) return
        val inFlight = if (notificationInFlight) notificationQueue.peekFirst() else null
        notificationQueue.clear()
        if (inFlight != null) notificationQueue.addLast(inFlight)
        val packetLimit = (mtu - 3).coerceAtLeast(FRAME_HEADER_SIZE + 1)
        notificationQueue.addAll(fragment(json.toByteArray(Charsets.UTF_8), currentSeq, packetLimit))
        pumpNotifications()
    }

    private fun pumpNotifications() {
        if (!running || !subscribed || notificationInFlight) return
        val device = activeDevice ?: return
        val server = gattServer ?: return
        val packet = notificationQueue.peekFirst() ?: return
        val track = server.getService(SERVICE)?.getCharacteristic(TRACK) ?: return
        val accepted = try {
            if (Build.VERSION.SDK_INT >= 33) {
                server.notifyCharacteristicChanged(device, track, false, packet) ==
                    BluetoothStatusCodes.SUCCESS
            } else {
                @Suppress("DEPRECATION")
                track.value = packet
                @Suppress("DEPRECATION")
                server.notifyCharacteristicChanged(device, track, false)
            }
        } catch (e: SecurityException) {
            Log.e(TAG, "Cannot notify iPhone; Bluetooth permission missing", e)
            false
        }
        if (accepted) {
            notificationInFlight = true
        } else {
            handler.postDelayed({ pumpNotifications() }, 100)
        }
    }

    private fun fragment(payload: ByteArray, transferId: Int, packetLimit: Int): List<ByteArray> {
        if (payload.isEmpty() || payload.size > MAX_MESSAGE_BYTES) return emptyList()
        val payloadLimit = (packetLimit - FRAME_HEADER_SIZE).coerceAtLeast(1)
        val count = (payload.size + payloadLimit - 1) / payloadLimit
        return (0 until count).map { index ->
            val start = index * payloadLimit
            val end = minOf(start + payloadLimit, payload.size)
            ByteArrayOutputStream(FRAME_HEADER_SIZE + end - start).apply {
                write(FRAME_MAGIC)
                write((transferId shr 8) and 0xFF)
                write(transferId and 0xFF)
                write((index shr 8) and 0xFF)
                write(index and 0xFF)
                write((payload.size shr 8) and 0xFF)
                write(payload.size and 0xFF)
                write(payload, start, end - start)
            }.toByteArray()
        }
    }

    private fun acceptFrame(channel: UUID, packet: ByteArray): ByteArray? {
        if (packet.size < FRAME_HEADER_SIZE || (packet[0].toInt() and 0xFF) != FRAME_MAGIC) return null
        val transferId = ((packet[1].toInt() and 0xFF) shl 8) or (packet[2].toInt() and 0xFF)
        val index = ((packet[3].toInt() and 0xFF) shl 8) or (packet[4].toInt() and 0xFF)
        val total = ((packet[5].toInt() and 0xFF) shl 8) or (packet[6].toInt() and 0xFF)
        val maxBytes = if (channel == ART_DATA) MAX_ARTWORK_BYTES else MAX_MESSAGE_BYTES
        if (total !in 1..maxBytes) return null

        if (index == 0) frameAssembler[channel] = PartialFrame(transferId, total)
        val partial = frameAssembler[channel] ?: return null
        if (partial.transferId != transferId || partial.totalBytes != total ||
            partial.nextIndex != index || partial.output.size() + packet.size - FRAME_HEADER_SIZE > total) {
            frameAssembler.remove(channel)
            return null
        }
        partial.output.write(packet, FRAME_HEADER_SIZE, packet.size - FRAME_HEADER_SIZE)
        partial.nextIndex++
        if (partial.output.size() == total) {
            frameAssembler.remove(channel)
            return partial.output.toByteArray()
        }
        return null
    }

    private fun handleMessage(channel: UUID, bytes: ByteArray) {
        when (channel) {
            GPS -> handleGps(bytes)
            ART_META -> handleArtMeta(bytes)
            ART_DATA -> handleArtChunk(bytes)
        }
    }

    private fun handleGps(value: ByteArray) {
        try {
            val msg = JSONObject(String(value, Charsets.UTF_8))
            if (msg.optString("type") != "gps") return
            handler.post {
                listener.onGps(
                    msg.getDouble("lat"),
                    msg.getDouble("lon"),
                    msg.optDouble("speedMps", -1.0),
                    msg.optDouble("headingDeg", -1.0),
                    msg.optDouble("altitudeM", 0.0),
                    msg.optDouble("hAccM", -1.0)
                )
            }
        } catch (e: Exception) {
            Log.w(TAG, "Bad GPS frame: ${e.message}")
        }
    }

    private fun handleArtMeta(value: ByteArray) {
        try {
            val meta = JSONObject(String(value, Charsets.UTF_8))
            val seq = meta.optInt("seq", -1)
            if (meta.optString("status") != "ok") {
                if (seq == currentSeq) handler.post { listener.onArtwork(seq, null, null) }
                return
            }
            val expectedBytes = meta.getInt("bytes")
            val expectedChunks = meta.getInt("chunks")
            if (expectedBytes !in 1..MAX_ARTWORK_BYTES || expectedChunks !in 1..100_000) {
                Log.w(TAG, "Rejected invalid artwork dimensions")
                return
            }
            artSeq = seq
            artExpectedBytes = expectedBytes
            artExpectedChunks = expectedChunks
            artNextIndex = 0
            artWriteOffset = 0
            artBuffer = ByteArray(artExpectedBytes)
            artSource = meta.optString("source", "online")
        } catch (e: Exception) {
            Log.w(TAG, "Bad artwork metadata: ${e.message}")
        }
    }

    private fun handleArtChunk(value: ByteArray) {
        if (value.size < 5 || artExpectedChunks == 0) return
        val seq = ((value[0].toInt() and 0xFF) shl 8) or (value[1].toInt() and 0xFF)
        val index = ((value[2].toInt() and 0xFF) shl 8) or (value[3].toInt() and 0xFF)
        if (seq != (artSeq and 0xFFFF)) return
        if (index != artNextIndex) {
            Log.w(TAG, "Artwork chunk gap (expected $artNextIndex, got $index)")
            artExpectedChunks = 0
            return
        }
        val payloadSize = value.size - 4
        if (artWriteOffset + payloadSize > artBuffer.size) {
            artExpectedChunks = 0
            return
        }
        System.arraycopy(value, 4, artBuffer, artWriteOffset, payloadSize)
        artWriteOffset += payloadSize
        artNextIndex++
        if (artNextIndex >= artExpectedChunks) {
            artExpectedChunks = 0
            if (artWriteOffset != artExpectedBytes || artSeq != currentSeq) return
            val bitmap = BitmapFactory.decodeByteArray(artBuffer, 0, artBuffer.size)
            val source = artSource
            handler.post { listener.onArtwork(artSeq, bitmap, source) }
        }
    }
}
