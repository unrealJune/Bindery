package app.bindery.sync

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import androidx.core.content.ContextCompat
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.ForegroundInfo
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import app.bindery.BinderyApp
import app.bindery.MainActivity
import app.bindery.R
import app.bindery.data.SyncSettings
import java.util.concurrent.TimeUnit

/** The background half of sync: the same engine, run when nobody is looking. */
class SyncWorker(context: Context, params: WorkerParameters) : CoroutineWorker(context, params) {

    override suspend fun doWork(): Result {
        val graph = (applicationContext as BinderyApp).graph

        val outcome = graph.sync.sync(beforeDownloads = { count ->
            // Books can be large and a first sync can be many of them. Asking to run in the
            // foreground lifts the ten-minute limit; when the system refuses (it may, from
            // the background) the work simply carries on within it and resumes next time.
            runCatching { setForeground(foregroundInfo(count)) }
        })

        if (outcome.updated.isNotEmpty() && graph.prefs.syncNow().notifyUpdates) {
            Notifications.bookUpdates(applicationContext, outcome.updated)
        }
        if (!outcome.failed) graph.sendDiagnostics()

        return if (outcome.failed && runAttemptCount < 3) Result.retry() else Result.success()
    }

    override suspend fun getForegroundInfo(): ForegroundInfo = foregroundInfo(0)

    private fun foregroundInfo(count: Int): ForegroundInfo {
        val notification = Notification.Builder(applicationContext, Notifications.SYNC)
            .setSmallIcon(R.drawable.ic_stat_book)
            .setContentTitle(if (count == 1) "Downloading a book" else "Downloading books")
            .setProgress(0, 0, true)
            .setOngoing(true)
            .build()

        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ForegroundInfo(Notifications.SYNC_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
        } else {
            ForegroundInfo(Notifications.SYNC_ID, notification)
        }
    }

    companion object {
        private const val PERIODIC = "bindery-sync-periodic"
        private const val SOON = "bindery-sync-soon"

        private val online = Constraints.Builder().setRequiredNetworkType(NetworkType.CONNECTED).build()

        /** Bring the periodic check in line with the settings; call whenever they change. */
        fun schedule(context: Context, settings: SyncSettings, paired: Boolean) {
            val work = WorkManager.getInstance(context)

            if (!paired || settings.intervalHours <= 0) {
                work.cancelUniqueWork(PERIODIC)
                return
            }

            val request = PeriodicWorkRequestBuilder<SyncWorker>(settings.intervalHours.toLong(), TimeUnit.HOURS)
                .setConstraints(online)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 10, TimeUnit.MINUTES)
                .build()

            work.enqueueUniquePeriodicWork(PERIODIC, ExistingPeriodicWorkPolicy.UPDATE, request)
        }

        /**
         * Sync as soon as there is a network. For things that must not be lost to the app
         * being closed: a position read offline, a download asked for on the way out.
         */
        fun soon(context: Context) {
            val request = OneTimeWorkRequestBuilder<SyncWorker>()
                .setConstraints(online)
                .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 1, TimeUnit.MINUTES)
                .build()

            WorkManager.getInstance(context).enqueueUniqueWork(SOON, ExistingWorkPolicy.REPLACE, request)
        }

        fun cancelAll(context: Context) {
            WorkManager.getInstance(context).cancelUniqueWork(PERIODIC)
            WorkManager.getInstance(context).cancelUniqueWork(SOON)
        }
    }
}

object Notifications {
    const val SYNC = "sync"
    const val UPDATES = "updates"
    const val SYNC_ID = 1
    private const val UPDATES_ID = 2

    fun createChannels(context: Context) {
        val manager = context.getSystemService(NotificationManager::class.java)

        manager.createNotificationChannel(
            NotificationChannel(SYNC, context.getString(R.string.channel_sync), NotificationManager.IMPORTANCE_LOW)
                .apply { description = context.getString(R.string.channel_sync_description) },
        )
        manager.createNotificationChannel(
            NotificationChannel(UPDATES, context.getString(R.string.channel_updates), NotificationManager.IMPORTANCE_DEFAULT)
                .apply { description = context.getString(R.string.channel_updates_description) },
        )
    }

    fun bookUpdates(context: Context, titles: List<String>) {
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return
        }

        val open = PendingIntent.getActivity(
            context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        val title = when (titles.size) {
            1 -> "${titles[0]} has new chapters"
            else -> "${titles.size} books have new chapters"
        }

        val notification = Notification.Builder(context, UPDATES)
            .setSmallIcon(R.drawable.ic_stat_book)
            .setContentTitle(title)
            .setContentText(if (titles.size == 1) "Downloaded and ready to read." else titles.joinToString(", "))
            .setStyle(Notification.BigTextStyle().bigText(if (titles.size == 1) "Downloaded and ready to read." else titles.joinToString("\n")))
            .setContentIntent(open)
            .setAutoCancel(true)
            .build()

        context.getSystemService(NotificationManager::class.java).notify(UPDATES_ID, notification)
    }
}
