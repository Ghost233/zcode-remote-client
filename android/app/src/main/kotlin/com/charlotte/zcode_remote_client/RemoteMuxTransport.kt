package com.charlotte.zcode_remote_client

import android.webkit.CookieManager
import okhttp3.HttpUrl.Companion.toHttpUrlOrNull
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.Response
import okhttp3.WebSocket
import okhttp3.WebSocketListener
import okio.ByteString
import java.util.concurrent.TimeUnit

/**
 * Owns the physical DSH socket outside the WebView. Only the same-origin
 * remote.mux endpoint is permitted. A physical disconnect is reported to
 * DSH's own reconnection logic; never replay an outbound RPC.
 */
internal object RemoteMuxTransport {
    // A hint only; the original sequence/ACK protocol still owns delivery.
    @Volatile var onReadable: ((String, String) -> Unit)? = null
    private val http = OkHttpClient.Builder()
        .followRedirects(false)
        .followSslRedirects(false)
        .callTimeout(12, TimeUnit.SECONDS)
        .pingInterval(15, TimeUnit.SECONDS)
        .build()
    private const val MAX_QUEUE_CHARS = 12 * 1024 * 1024
    private const val MAX_EVENTS = 512
    private val ids = Regex("[a-zA-Z0-9_-]{1,96}")
    private val sockets = mutableMapOf<String, Connection>()

    @Synchronized
    fun hasLiveSocket(): Boolean = sockets.values.any { !it.terminal }

    @Synchronized
    fun call(op: String, owner: String, id: String, rawUrl: String?,
             origin: String?, value: String?, code: Int?, ack: Long?): Any? {
        require(ids.matches(owner))
        if (op == "dispose") {
            sockets.keys.filter { it.startsWith("$owner:") }.forEach { key ->
                sockets.remove(key)?.socket?.cancel()
            }
            return null
        }
        require(ids.matches(id))
        val key = "$owner:$id"
        if (op == "open") {
            require(sockets.size < 24 && !sockets.containsKey(key))
            val source = requireNotNull(origin?.toHttpUrlOrNull())
            val target = requireNotNull(rawUrl?.toHttpUrlOrNull())
            require(source.scheme == target.scheme && source.host == target.host &&
                source.port == target.port && target.encodedPath == "/api/remote.mux" &&
                target.username.isEmpty() && target.password.isEmpty() && target.fragment == null)
            val request = Request.Builder().url(target).header("Origin", origin)
            CookieManager.getInstance().getCookie(target.toString())?.let {
                request.header("Cookie", it)
            }
            val connection = Connection(key)
            sockets[key] = connection
            try {
                connection.socket = http.newWebSocket(request.build(), connection)
            } catch (ex: Exception) {
                sockets.remove(key)
                throw ex
            }
            return null
        }
        val connection = sockets[key] ?: return if (op == "poll") {
            mapOf("sequence" to 0L, "events" to listOf(mapOf("t" to "fail", "reason" to "native_connection_gone")))
        } else null
        return when (op) {
            "send" -> {
                if (!connection.terminal && !connection.socket.send(requireNotNull(value))) {
                    connection.finish("fail")
                    connection.socket.cancel()
                }
                null
            }
            "close" -> {
                if (!connection.terminal) {
                    connection.socket.close(code ?: 1000, value)
                }
                null
            }
            "discard" -> {
                sockets.remove(key)
                connection.socket.cancel()
                null
            }
            "poll" -> connection.poll(ack ?: 0L)
            else -> error("Unknown operation")
        }
    }

    private class Connection(private val key: String) : WebSocketListener() {
        lateinit var socket: WebSocket
        val events = ArrayDeque<Map<String, Any?>>()
        var queueChars = 0
        var terminal = false
        private var endEvent: Map<String, Any?>? = null
        private var nextSequence = 0L
        private var pending: Delivery? = null

        private fun signalReadable() {
            onReadable?.invoke(key.substringBefore(':'), key.substringAfter(':'))
        }

        private data class Delivery(
            val sequence: Long,
            val events: List<Map<String, Any?>>,
            val chars: Int,
        ) {
            fun wire() = mapOf("sequence" to sequence, "events" to events)
        }

        fun add(data: Map<String, Any?>, size: Int = 0) {
            synchronized(RemoteMuxTransport) {
                if (terminal || sockets[key] !== this) return
                val retained = pending
                if (size > MAX_QUEUE_CHARS - queueChars - (retained?.chars ?: 0) ||
                    events.size + (retained?.events?.size ?: 0) >= MAX_EVENTS
                ) {
                    events.clear()
                    queueChars = 0
                    finish("fail", reason = "native_queue_limit")
                    socket.cancel()
                    return
                }
                val wasEmpty = events.isEmpty()
                queueChars += size
                events.add(data)
                if (wasEmpty) signalReadable()
            }
        }

        fun finish(type: String, code: Int? = null, reason: String? = null) {
            synchronized(RemoteMuxTransport) {
                if (terminal || sockets[key] !== this) return
                terminal = true
                endEvent = mapOf("t" to type, "code" to code, "reason" to reason)
                signalReadable()
            }
        }

        fun poll(ack: Long): Map<String, Any> {
            // A polled batch is still undelivered until the page confirms it.
            // Suspension can lose a MethodChannel-to-WebView callback.
            pending?.let { if (ack == it.sequence) pending = null else return it.wire() }
            val result = mutableListOf<Map<String, Any?>>()
            // Bound each hop; a single large history snapshot is permitted.
            var chars = 0
            while (events.isNotEmpty() && result.size < 32 && chars < 128 * 1024) {
                val event = events.removeFirst()
                chars += (event["data"] as? String)?.length ?: 0
                result.add(event)
            }
            queueChars -= chars
            if (events.isEmpty() && terminal) {
                endEvent?.let(result::add)
                endEvent = null
            }
            if (result.isEmpty()) return mapOf("sequence" to 0L, "events" to result)
            return Delivery(++nextSequence, result, chars).also { pending = it }.wire()
        }

        override fun onOpen(webSocket: WebSocket, response: Response) =
            add(mapOf("t" to "open", "extensions" to response.header("Sec-WebSocket-Extensions", "")))

        override fun onMessage(webSocket: WebSocket, text: String) =
            add(mapOf("t" to "message", "data" to text), text.length)

        override fun onMessage(webSocket: WebSocket, bytes: ByteString) {
            // The Station mux carries JSON text; fail visibly if this changes.
            finish("fail", reason = "native_unsupported_frame")
            webSocket.cancel()
        }

        override fun onClosing(webSocket: WebSocket, code: Int, reason: String) {
            webSocket.close(if (code == 1005) 1000 else code, null)
        }

        override fun onClosed(webSocket: WebSocket, code: Int, reason: String) =
            finish("close", code, reason)

        override fun onFailure(webSocket: WebSocket, t: Throwable, response: Response?) =
            finish("fail", reason = "native_socket_failure")
    }
}
