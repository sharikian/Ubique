package dev.sharik.ubique.service.models

data class NotificationParams(
    val title: String = "Ubique",
    val stopText: String = "STOP",
    val onlyStatisticsProxy: Boolean = false,
    val showStopAction: Boolean = true,
)
