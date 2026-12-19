package dev.sharik.ubique.service

import dev.sharik.ubique.service.models.NotificationParams
import dev.sharik.ubique.service.models.VpnOptions
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow

data class NotificationRoute(val switches: Int = 0, val country: String = "", val switchText: String? = null)

object ServiceConfig {
    @Volatile
    private var currentVpnOptions: VpnOptions? = null
    private val mutableNotificationParams = MutableStateFlow(NotificationParams())
    private val mutableNotificationRoute = MutableStateFlow(NotificationRoute())
    private val mutableMitm = MutableStateFlow(false)

    val vpnOptions: VpnOptions?
        get() = currentVpnOptions

    val notificationParams = mutableNotificationParams.asStateFlow()
    val notificationRoute = mutableNotificationRoute.asStateFlow()

    val mitm = mutableMitm.asStateFlow()

    fun updateVpnOptions(options: VpnOptions) {
        currentVpnOptions = options
    }

    fun updateNotificationParams(params: NotificationParams) {
        mutableNotificationParams.value = params
    }

    fun updateNotificationRoute(switches: Int, country: String, switchText: String? = null) {
        mutableNotificationRoute.value = NotificationRoute(switches, country, switchText)
    }

    fun updateMitm(enabled: Boolean) {
        mutableMitm.value = enabled
    }
}
