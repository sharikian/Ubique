package dev.sharik.ubique

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

class SwitchActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        ServiceState.requestAutoSwitch()
    }
}
