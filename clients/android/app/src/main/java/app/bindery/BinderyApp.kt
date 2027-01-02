package app.bindery

import android.app.Application
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.ProcessLifecycleOwner
import app.bindery.data.BinderyApi
import app.bindery.data.BinderyDb
import app.bindery.data.BookFiles
import app.bindery.data.DiagnosticsLog
import app.bindery.data.Prefs
import app.bindery.sync.Notifications
import app.bindery.sync.SyncEngine
import app.bindery.sync.SyncWorker
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch

/** Everything that lives as long as the process. Small enough not to want a DI framework. */
class AppGraph(app: Application) {
    val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    val prefs = Prefs(app)
    val db = BinderyDb.open(app)
    val files = BookFiles(app)
    val sync = SyncEngine(app, prefs, db, files)
    val diagnostics = DiagnosticsLog(app.filesDir) { prefs.syncNow().shareDiagnostics }

    /** Rides along with a sync that got through: the network is up and already awake. */
    suspend fun sendDiagnostics() {
        if (prefs.syncNow().wifiOnly && sync.isMetered()) return
        val pairing = prefs.pairingNow()?.takeUnless { it.rejected } ?: return
        diagnostics.send(BinderyApi(pairing.serverUrl, pairing.token))
    }
}

/** Open only so a test can start WorkManager, which Android does before this in real life. */
open class BinderyApp : Application() {
    lateinit var graph: AppGraph
        private set

    override fun onCreate() {
        super.onCreate()
        graph = AppGraph(this)
        Notifications.createChannels(this)
        graph.diagnostics.watchForCrashes()
        graph.scope.launch { graph.diagnostics.noteExits(this@BinderyApp) }

        // The periodic check follows the settings and the pairing, wherever they change.
        graph.scope.launch {
            combine(graph.prefs.sync, graph.prefs.pairing.map { it != null && !it.rejected }.distinctUntilChanged()) { settings, paired ->
                settings to paired
            }.collect { (settings, paired) -> SyncWorker.schedule(this@BinderyApp, settings, paired) }
        }

        // Opening the app is the strongest hint there is that the shelf should be current.
        ProcessLifecycleOwner.get().lifecycle.addObserver(object : DefaultLifecycleObserver {
            override fun onStart(owner: LifecycleOwner) {
                graph.scope.launch { if (!graph.sync.sync().failed) graph.sendDiagnostics() }
            }
        })
    }
}
