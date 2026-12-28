package dev.sharik.ubique.common

import android.content.ComponentName

object Components {
    const val PACKAGE_NAME = "dev.sharik.ubique"

    val mainActivity =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.MainActivity")

    val quickActionActivity =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.QuickActionActivity")

    val switchActionReceiver =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.SwitchActionReceiver")

    val serviceBroadcastReceiver =
        ComponentName(GlobalState.packageName, "${PACKAGE_NAME}.ServiceBroadcastReceiver")
}
