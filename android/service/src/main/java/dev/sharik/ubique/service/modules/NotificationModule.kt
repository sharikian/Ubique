package dev.sharik.ubique.service.modules

import android.app.Notification.FOREGROUND_SERVICE_IMMEDIATE
import android.app.Service
import android.app.PendingIntent
import android.app.Service.STOP_FOREGROUND_REMOVE
import android.content.Intent
import android.os.Build
import android.os.PowerManager
import java.util.Locale
import androidx.core.app.NotificationCompat
import androidx.core.content.getSystemService
import dev.sharik.ubique.common.Components
import dev.sharik.ubique.common.GlobalState
import dev.sharik.ubique.common.QuickAction
import dev.sharik.ubique.common.ensureNotificationChannel
import dev.sharik.ubique.common.quickIntent
import dev.sharik.ubique.common.receiveBroadcastFlow
import dev.sharik.ubique.common.startForeground
import dev.sharik.ubique.common.toPendingIntent
import dev.sharik.ubique.service.R
import dev.sharik.ubique.service.ServiceConfig
import dev.sharik.ubique.service.SpeedTextReader
import dev.sharik.ubique.service.models.NotificationParams
import dev.sharik.ubique.service.NotificationRoute
import dev.sharik.ubique.service.models.getTotalTrafficText
import dev.sharik.ubique.core.Core
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.launch

private data class ExtendedNotificationParams(
    val title: String,
    val stopText: String,
    val showStopAction: Boolean,
    val switchText: String?,
    val contentText: String,
    val expandedText: String,
)

internal class NotificationModule(
    private val service: Service,
    private val scope: CoroutineScope,
) : ServiceModule {
    private val speedTexts = SpeedTextReader()

    private fun NotificationParams.extended(route: NotificationRoute): ExtendedNotificationParams {
        val speed = speedTexts.read(onlyStatisticsProxy)
        val total = Core.getTotalTrafficText(onlyStatisticsProxy)
        val switches = "⇄${route.switches}"
        val compact = listOf(speed, total, switches).filter(String::isNotBlank).joinToString("  ·  ")
        val country = route.country.takeIf { it.matches(Regex("[A-Z]{2}")) }
            ?.let { Locale.Builder().setRegion(it).build().displayCountry }
        return ExtendedNotificationParams(
            title,
            stopText,
            showStopAction,
            route.switchText,
            compact,
            listOfNotNull(speed, "$total   $switches", country)
                .filter(String::isNotBlank).joinToString("\n"),
        )
    }

    override fun start() {
        service.ensureNotificationChannel()
        update(ServiceConfig.notificationParams.value.extended(ServiceConfig.notificationRoute.value))
        scope.launch {
            // Some ROMs, vivo's among them, drop updates posted behind the
            // keyguard, so unlocking restarts the loop to post once more.
            // SystemUI, an app, sends USER_PRESENT, which a receiver that is
            // not exported never gets; all three actions are protected.
            service.receiveBroadcastFlow(exported = true) {
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
                addAction(Intent.ACTION_USER_PRESENT)
            }.map { intent ->
                intent.action != Intent.ACTION_SCREEN_OFF
            }.onStart {
                emit(isScreenOn())
            }.collectLatest { screenOn ->
                if (!screenOn) return@collectLatest
                combine(
                    flow {
                        emit(Unit)
                        while (true) {
                            delay(1_000)
                            emit(Unit)
                        }
                    },
                    ServiceConfig.notificationParams,
                    ServiceConfig.notificationRoute,
                ) { _, params, route ->
                    params.extended(route)
                }.distinctUntilChanged()
                    .collect(::update)
            }
        }
    }

    private fun isScreenOn() =
        service.getSystemService<PowerManager>()?.isInteractive ?: true

    private val notificationBuilder: NotificationCompat.Builder by lazy {
        val intent = Intent().setComponent(Components.mainActivity)

        NotificationCompat.Builder(
            service,
            GlobalState.NOTIFICATION_CHANNEL,
        ).apply {
            setSmallIcon(R.drawable.ic_service)
            setContentTitle("Ubique")
            setContentIntent(intent.toPendingIntent)
            setPriority(NotificationCompat.PRIORITY_LOW)
            setCategory(NotificationCompat.CATEGORY_SERVICE)
            setOngoing(true)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                foregroundServiceBehavior = FOREGROUND_SERVICE_IMMEDIATE
            }
            setShowWhen(true)
            setOnlyAlertOnce(true)
        }
    }

    private val stopIntent by lazy { QuickAction.STOP.quickIntent.toPendingIntent }
    private val switchIntent by lazy {
        PendingIntent.getBroadcast(
            service,
            0,
            Intent().setComponent(Components.switchActionReceiver),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun update(params: ExtendedNotificationParams) {
        service.startForeground(
            with(notificationBuilder) {
                setContentTitle(params.title)
                setContentText(params.contentText)
                setStyle(NotificationCompat.BigTextStyle().bigText(params.expandedText))
                clearActions()
                if (params.showStopAction) {
                    addAction(0, params.stopText, stopIntent)
                }
                params.switchText?.let { addAction(0, it, switchIntent) }
                build()
            },
        )
    }

    @Suppress("DEPRECATION")
    override fun stop() {
        ServiceConfig.updateNotificationRoute(0, "")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            service.stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            service.stopForeground(true)
        }
    }
}
