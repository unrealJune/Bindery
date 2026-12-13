package app.bindery.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.material3.ExperimentalMaterial3ExpressiveApi
import androidx.compose.material3.MaterialShapes
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.toShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bindery.BinderyApp
import app.bindery.data.BookRow
import coil3.compose.AsyncImage
import kotlin.math.absoluteValue

/**
 * A book's cover from the device, or — for the many web serials that have none — a jacket
 * made from its title: one of the theme's containers and one of Material's shapes, chosen
 * by the book so it is the same every time.
 */
@OptIn(ExperimentalMaterial3ExpressiveApi::class)
@Composable
fun Cover(book: BookRow, modifier: Modifier = Modifier, titled: Boolean = true) {
    val files = (LocalContext.current.applicationContext as? BinderyApp)?.graph?.files
    val file = remember(book.id, book.coverRevision) { files?.cover(book.id)?.takeIf { book.coverRevision != null && it.exists() } }

    if (file != null) {
        AsyncImage(model = file, contentDescription = null, contentScale = ContentScale.Crop, modifier = modifier)
        return
    }

    val scheme = MaterialTheme.colorScheme
    val seed = book.id.hashCode().absoluteValue
    val (container, content) = listOf(
        scheme.primary to scheme.onPrimary,
        scheme.tertiary to scheme.onTertiary,
        scheme.secondary to scheme.onSecondary,
        scheme.inverseSurface to scheme.inverseOnSurface,
    )[seed % 4]
    val shape = listOf(
        MaterialShapes.Cookie9Sided, MaterialShapes.Sunny, MaterialShapes.Clover4Leaf, MaterialShapes.Arch,
        MaterialShapes.Pentagon, MaterialShapes.Gem, MaterialShapes.Flower, MaterialShapes.Cookie6Sided,
    )[(seed / 4) % 8].toShape()

    BoxWithConstraints(modifier.background(container)) {
        // The shape is most of the jacket and runs off its corner, the way a printed one would.
        val size = maxWidth * 0.95f
        Box(
            Modifier.align(Alignment.TopEnd).offset(x = size * 0.3f, y = -size * 0.22f).size(size)
                .clip(shape).background(content.copy(alpha = 0.2f)),
        )
        if (titled) {
            Text(
                book.title,
                color = content,
                style = if (maxWidth > 130.dp) MaterialTheme.typography.titleMediumEmphasized else MaterialTheme.typography.titleSmallEmphasized,
                textAlign = TextAlign.Start,
                maxLines = 4,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.align(Alignment.BottomStart).padding(start = 12.dp, end = 12.dp, bottom = 14.dp),
            )
        }
    }
}
