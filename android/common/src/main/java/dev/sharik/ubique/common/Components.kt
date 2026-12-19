package dev.sharik.ubique.common

import android.content.ComponentName

object Components {
    const val PACKAGE_NAME = "dev.sharik.ubique"

    val mainActivity =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.MainActivity")

    val quickActionActivity =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.QuickActionActivity")

    val switchActionActivity =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.SwitchActionActivity")

    val serviceBroadcastReceiver =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.ServiceBroadcastReceiver")
}
