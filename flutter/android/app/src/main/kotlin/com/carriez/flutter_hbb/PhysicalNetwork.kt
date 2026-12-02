package com.carriez.flutter_hbb

import android.content.Context
import android.net.ConnectivityManager
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.util.Log
import ffi.FFI
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetSocketAddress
import java.util.concurrent.Executors

internal class PhysicalNetwork(context: Context) {
    private val manager = context.getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
    private val executor = Executors.newSingleThreadExecutor()
    private var current: Network? = null
    private var currentUseDefault = false
    private var initialized = false
    private var lastReady: Boolean? = null
    private var lastLocal: Boolean? = null

    fun start() {
        scheduleBind()
        val physicalRequest = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        runCatching {
            manager.registerNetworkCallback(physicalRequest, object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) = scheduleBind()
                override fun onCapabilitiesChanged(network: Network, caps: NetworkCapabilities) = scheduleBind()
                override fun onLost(network: Network) = scheduleBind(exclude = network)
            })
        }.onFailure { Log.w("PhysicalNetwork", "Could not monitor physical networks", it) }

        val vpnRequest = NetworkRequest.Builder()
            .addTransportType(NetworkCapabilities.TRANSPORT_VPN)
            .removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        runCatching {
            manager.registerNetworkCallback(vpnRequest, object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) = scheduleBind()
                override fun onLost(network: Network) = scheduleBind()
            })
        }.onFailure { Log.w("PhysicalNetwork", "Could not monitor VPN state", it) }
    }

    private fun scheduleBind(exclude: Network? = null) {
        executor.execute { bind(exclude) }
    }

    private fun reportState(ready: Boolean, local: Boolean) {
        if (lastReady == ready && lastLocal == local) return
        lastReady = ready
        lastLocal = local
        FFI.setPhysicalNetworkReady(ready, local)
    }

    private fun canBypassViaPhysical(network: Network): Boolean {
        val probeHost = "your-server.example.com"
        return runCatching {
            network.socketFactory.createSocket().use { sock ->
                sock.connect(InetSocketAddress(probeHost, 21116), 1500)
            }
            DatagramSocket().use { dgram ->
                network.bindSocket(dgram)
                dgram.connect(InetSocketAddress(probeHost, 21117))
                dgram.send(DatagramPacket(ByteArray(1), 1))
            }
            true
        }.onFailure {
            Log.i("PhysicalNetwork", "Physical bypass blocked under VPN, falling back to default network: ${it.message}")
        }.getOrDefault(false)
    }

    @Suppress("DEPRECATION")
    private fun bindProcess(network: Network?): Boolean {
        return runCatching {
            if (Build.VERSION.SDK_INT >= 23) manager.bindProcessToNetwork(network)
            else ConnectivityManager.setProcessDefaultNetwork(network)
        }.onFailure { Log.w("PhysicalNetwork", "Could not bind network=$network", it) }
            .getOrDefault(false)
    }

    @Synchronized
    @Suppress("DEPRECATION")
    private fun bind(exclude: Network? = null) {
        val all = manager.allNetworks
        val active = manager.activeNetwork
        val activeCaps = active?.let(manager::getNetworkCapabilities)
        val vpnActive = (activeCaps?.hasTransport(NetworkCapabilities.TRANSPORT_VPN) == true) ||
            all.any { net ->
                val caps = manager.getNetworkCapabilities(net)
                caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
            }
        val next = all.asSequence().filter { it != exclude }.mapNotNull { network ->
            val caps = manager.getNetworkCapabilities(network) ?: return@mapNotNull null
            if (caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) ||
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)) {
                return@mapNotNull null
            }
            val transport = transportTier(caps)
            if (transport == 0) return@mapNotNull null
            val validated = caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            network to (transport + if (validated) 4 else 0)
        }.maxByOrNull { it.second }?.first

        // Without an active VPN, keep process routing on Android's system default network
        // so Wi-Fi AP roaming or transient validation blips do not yank live sockets onto
        // cellular and trigger EPERM/ENETUNREACH.
        if (!vpnActive) {
            if (!initialized || !currentUseDefault || current != null) {
                bindProcess(null)
                current = null
                currentUseDefault = true
                initialized = true
            }
            val effectiveCaps = if (active != null && active != exclude &&
                activeCaps != null && activeCaps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            ) {
                activeCaps
            } else {
                next?.let(manager::getNetworkCapabilities)
            }
            val ready = effectiveCaps != null
            val local = effectiveCaps?.let {
                it.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                    it.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            } ?: false
            reportState(ready, local)
            return
        }

        // Under VPN, prefer keeping the current bound physical network if it is still up
        // with at least the same transport tier, avoiding Wi-Fi <-> cellular thrashing.
        val stickyCurrent = current?.takeIf { cur ->
            cur != exclude && all.contains(cur) && run {
                val curCaps = manager.getNetworkCapabilities(cur)
                curCaps != null &&
                    !curCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN) &&
                    curCaps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
                    curCaps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET) &&
                    transportTier(curCaps) >= (next?.let(manager::getNetworkCapabilities)?.let(::transportTier) ?: 0)
            }
        }
        val candidate = stickyCurrent ?: next

        // If a VPN is active and blocks physical-network bypass (EPERM), unbind process
        // so sockets route through the system default (VPN) network without os error 1.
        if (candidate == null || (!initialized || currentUseDefault || current != candidate) && !canBypassViaPhysical(candidate)) {
            if (initialized && currentUseDefault) {
                reportState(true, false)
                return
            }
            bindProcess(null)
            current = null
            currentUseDefault = true
            initialized = true
            reportState(true, false)
            return
        }

        if (initialized && !currentUseDefault && current == candidate) {
            val caps = candidate.let(manager::getNetworkCapabilities)
            val local = caps?.let {
                it.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                    it.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
            } ?: false
            reportState(true, local)
            return
        }
        val bound = bindProcess(candidate)
        current = if (bound) candidate else null
        currentUseDefault = false
        initialized = true
        val capabilities = current?.let(manager::getNetworkCapabilities)
        val local = capabilities?.let {
            it.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ||
                it.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET)
        } ?: false
        reportState(bound || vpnActive, local)
    }

    private fun transportTier(caps: NetworkCapabilities): Int = when {
        caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> 3
        caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> 2
        caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> 1
        else -> 0
    }
}
