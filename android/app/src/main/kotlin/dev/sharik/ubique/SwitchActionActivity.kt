package dev.sharik.ubique

import android.app.Activity
import android.content.Intent
import android.os.Bundle
import dev.sharik.ubique.common.Components

class SwitchActionActivity : Activity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (!ServiceState.requestAutoSwitch()) {
            startActivity(Intent().setComponent(Components.mainActivity).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            })
        }
        finish()
    }
}
