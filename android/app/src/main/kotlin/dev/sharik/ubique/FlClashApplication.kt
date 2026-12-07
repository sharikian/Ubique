package dev.sharik.ubique

import android.app.Application
import android.content.Context
import dev.sharik.ubique.common.GlobalState

class FlClashApplication : Application() {
    override fun attachBaseContext(base: Context?) {
        super.attachBaseContext(base)
        GlobalState.init(this)
    }
}
