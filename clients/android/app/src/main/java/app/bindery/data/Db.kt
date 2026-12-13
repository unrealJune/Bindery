package app.bindery.data

import android.content.Context
import androidx.room.ColumnInfo
import androidx.room.Dao
import androidx.room.Database
import androidx.room.Embedded
import androidx.room.Entity
import androidx.room.PrimaryKey
import androidx.room.Query
import androidx.room.Room
import androidx.room.RoomDatabase
import androidx.room.TypeConverter
import androidx.room.TypeConverters
import androidx.room.Upsert
import kotlinx.coroutines.flow.Flow

/**
 * A book on the shelf. The first block mirrors the server's record; the second is what this
 * device knows that the server does not.
 */
@Entity(tableName = "books")
data class BookRow(
    @PrimaryKey val id: String,
    val revision: String,
    val title: String,
    val sortTitle: String,
    val authors: List<String>,
    val seriesName: String?,
    val seriesIndex: Double?,
    val summary: String?,
    val tags: List<String>,
    val chapters: Int?,
    val addedAt: Long,
    val updatedAt: Long,
    val sourceUrl: String?,
    val coverHref: String?,
    val fileHref: String?,
    val remoteSha: String?,
    val remoteSize: Long,

    /** Hash of the EPUB on this device; null when there is none. */
    val localSha: String? = null,
    /** Whether this book should be kept on the device and kept current. */
    val wanted: Boolean = true,
    /** The file was replaced by a newer one since the book was last opened. */
    val hasNewContent: Boolean = false,
    val lastOpenedAt: Long? = null,
    /** The book revision the stored cover was fetched at. */
    val coverRevision: String? = null,
    val downloadFailed: Boolean = false,
) {
    val hasCover: Boolean get() = coverHref != null
    val isDownloaded: Boolean get() = localSha != null
    val needsDownload: Boolean get() = wanted && fileHref != null && (localSha == null || localSha != remoteSha)
    val authorLine: String get() = authors.joinToString(", ")
}

/** Where the person is in a book — the contract's Locator, plus sync bookkeeping. */
@Entity(tableName = "positions")
data class PositionRow(
    @PrimaryKey val bookId: String,
    val href: String?,
    val spineIndex: Int,
    val progression: Double,
    val totalProgression: Double,
    val readAt: Long,
    /** Changed here and not yet pushed. */
    val dirty: Boolean,
    /** Set when the position was adopted from another device. */
    val deviceName: String? = null,
    /** A position from a reader that does not speak locators: only the percentage is real. */
    @ColumnInfo(defaultValue = "0") val approximate: Boolean = false,
)

data class BookWithPosition(
    @Embedded val book: BookRow,
    @ColumnInfo(name = "p_total") val progress: Double?,
    @ColumnInfo(name = "p_readAt") val readAt: Long?,
)

@Dao
interface BookDao {
    @Query(
        """SELECT b.*, p.totalProgression AS p_total, p.readAt AS p_readAt
           FROM books b LEFT JOIN positions p ON p.bookId = b.id
           ORDER BY b.sortTitle COLLATE NOCASE""",
    )
    fun observeAll(): Flow<List<BookWithPosition>>

    @Query(
        """SELECT b.*, p.totalProgression AS p_total, p.readAt AS p_readAt
           FROM books b LEFT JOIN positions p ON p.bookId = b.id WHERE b.id = :id""",
    )
    fun observe(id: String): Flow<BookWithPosition?>

    @Query("SELECT * FROM books")
    suspend fun all(): List<BookRow>

    @Query("SELECT * FROM books WHERE id = :id")
    suspend fun find(id: String): BookRow?

    @Upsert
    suspend fun upsert(rows: List<BookRow>)

    @Upsert
    suspend fun upsert(row: BookRow)

    @Query("DELETE FROM books WHERE id IN (:ids)")
    suspend fun delete(ids: List<String>)

    @Query("DELETE FROM books")
    suspend fun clear()

    @Query("UPDATE books SET wanted = :wanted, downloadFailed = 0 WHERE id = :id")
    suspend fun setWanted(id: String, wanted: Boolean)

    @Query("UPDATE books SET wanted = 1, downloadFailed = 0")
    suspend fun wantAll()

    @Query("UPDATE books SET localSha = :sha, hasNewContent = :hasNew, downloadFailed = 0 WHERE id = :id")
    suspend fun setDownloaded(id: String, sha: String?, hasNew: Boolean)

    @Query("UPDATE books SET downloadFailed = 1 WHERE id = :id")
    suspend fun setFailed(id: String)

    @Query("UPDATE books SET coverRevision = :revision WHERE id = :id")
    suspend fun setCoverRevision(id: String, revision: String?)

    @Query("UPDATE books SET lastOpenedAt = :at, hasNewContent = 0 WHERE id = :id")
    suspend fun markOpened(id: String, at: Long)
}

@Dao
interface PositionDao {
    @Query("SELECT * FROM positions WHERE bookId = :bookId")
    suspend fun find(bookId: String): PositionRow?

    @Query("SELECT * FROM positions WHERE dirty = 1")
    suspend fun dirty(): List<PositionRow>

    @Query("SELECT * FROM positions")
    suspend fun all(): List<PositionRow>

    @Upsert
    suspend fun upsert(row: PositionRow)

    /** Only if nothing was read in the meantime: a push that raced a page turn stays dirty. */
    @Query("UPDATE positions SET dirty = 0 WHERE bookId = :bookId AND readAt = :readAt")
    suspend fun markPushed(bookId: String, readAt: Long)

    @Query("DELETE FROM positions WHERE bookId IN (:ids)")
    suspend fun delete(ids: List<String>)

    @Query("DELETE FROM positions")
    suspend fun clear()
}

class Converters {
    // The unit separator cannot appear in a name or a tag, so no escaping is needed.
    @TypeConverter fun fromList(value: List<String>): String = value.joinToString("\u001f")
    @TypeConverter fun toList(value: String): List<String> = if (value.isEmpty()) emptyList() else value.split("\u001f")
}

@Database(entities = [BookRow::class, PositionRow::class], version = 1, exportSchema = true)
@TypeConverters(Converters::class)
abstract class BinderyDb : RoomDatabase() {
    abstract fun books(): BookDao
    abstract fun positions(): PositionDao

    companion object {
        fun open(context: Context): BinderyDb =
            Room.databaseBuilder(context, BinderyDb::class.java, "bindery.db").build()
    }
}
