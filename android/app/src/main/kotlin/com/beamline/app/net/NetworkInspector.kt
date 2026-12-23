package com.beamline.app.net

import com.beamline.app.core.LinkType
import com.beamline.app.core.LocalInterfaceSummary
import java.net.Inet4Address
import java.net.NetworkInterface

object NetworkInspector {
    fun localInterfaces(): List<LocalInterfaceSummary> {
        val out = mutableListOf<LocalInterfaceSummary>()
        runCatching {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return emptyList()
            while (interfaces.hasMoreElements()) {
                val nif = interfaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                val name = nif.name ?: continue
                if (name.startsWith("rmnet") || name.startsWith("dummy") || name.startsWith("tun") || name.startsWith("sit")) {
                    continue
                }
                val linkType = classifyInterface(name)
                val addrs = nif.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr.isLoopbackAddress) continue
                    val raw = addr.hostAddress?.substringBefore('%') ?: continue
                    val isV6 = addr !is Inet4Address
                    if (isV6 && raw.startsWith("fe80:", ignoreCase = true) && linkType != LinkType.wiredEthernet) {
                        continue
                    }
                    out.add(LocalInterfaceSummary(name = name, address = raw, linkType = linkType, isIPv6 = isV6))
                }
            }
        }
        return out.sortedWith(
            compareByDescending<LocalInterfaceSummary> { it.linkType.priority }
                .thenBy { it.isIPv6 }
                .thenBy { it.address }
        )
    }

    fun broadcastAddresses(): List<String> {
        val targets = linkedSetOf("255.255.255.255")
        runCatching {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return targets.toList()
            while (interfaces.hasMoreElements()) {
                val nif = interfaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                val name = nif.name.orEmpty()
                if (name.startsWith("rmnet") || name.startsWith("tun")) continue
                for (ia in nif.interfaceAddresses) {
                    val bcast = ia.broadcast ?: continue
                    val ip = bcast.hostAddress
                    if (!ip.isNullOrBlank() && ip != "0.0.0.0") {
                        targets.add(ip)
                    }
                }
            }
        }
        return targets.toList()
    }

    fun classifyInterface(interfaceName: String?): LinkType {
        val n = interfaceName?.lowercase().orEmpty()
        return when {
            n == "lo" || n == "lo0" -> LinkType.usbADB
            n.startsWith("rndis") || n.startsWith("ncm") || n.startsWith("usb") || n.startsWith("eth") -> LinkType.wiredEthernet
            n.startsWith("p2p") -> LinkType.peerToPeerWiFi
            n.startsWith("wlan") || n.startsWith("ap") || n.startsWith("swlan") -> LinkType.wifi
            else -> LinkType.manual
        }
    }

    fun inferLinkTypeForRemoteHost(remoteHost: String): LinkType {
        if (remoteHost == "127.0.0.1" || remoteHost == "::1" || remoteHost == "localhost") {
            return LinkType.usbADB
        }
        if (remoteHost.startsWith("169.254.")) {
            return LinkType.wiredEthernet
        }
        // Match subnet prefix against local IPv4 interfaces to spot USB NCM tethering vs Wi-Fi
        val targetBytes = parseIPv4(remoteHost) ?: return LinkType.wifi
        runCatching {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return LinkType.wifi
            while (interfaces.hasMoreElements()) {
                val nif = interfaces.nextElement()
                if (!nif.isUp || nif.isLoopback) continue
                for (ia in nif.interfaceAddresses) {
                    val local = ia.address as? Inet4Address ?: continue
                    val prefix = ia.networkPrefixLength.toInt().coerceIn(0, 32)
                    if (prefix == 0) continue
                    val mask = if (prefix == 32) -1 else (-1 shl (32 - prefix))
                    val localInt = bytesToInt(local.address)
                    val targetInt = bytesToInt(targetBytes)
                    if ((localInt and mask) == (targetInt and mask)) {
                        return classifyInterface(nif.name)
                    }
                }
            }
        }
        return LinkType.wifi
    }

    private fun parseIPv4(ip: String): ByteArray? {
        val parts = ip.split(".")
        if (parts.size != 4) return null
        val out = ByteArray(4)
        for (i in 0 until 4) {
            val v = parts[i].toIntOrNull() ?: return null
            if (v !in 0..255) return null
            out[i] = v.toByte()
        }
        return out
    }

    private fun bytesToInt(b: ByteArray): Int =
        ((b[0].toInt() and 0xFF) shl 24) or
            ((b[1].toInt() and 0xFF) shl 16) or
            ((b[2].toInt() and 0xFF) shl 8) or
            (b[3].toInt() and 0xFF)
}
