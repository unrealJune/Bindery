package app.bindery.ui.reader

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.core.LinearOutSlowInEasing
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.systemGestureExclusion
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.Undo
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.platform.LocalViewConfiguration
import androidx.compose.ui.semantics.ProgressBarRangeInfo
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.progressBarRangeInfo
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.setProgress
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import app.bindery.epub.Scrub
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.math.abs
import kotlin.math.roundToInt

/** How long a finger rests before it has hold of the scrubber. */
private const val HOLD = 250L
/** How far from the middle a finger can be and still be on the foot. */
private val GRIP = 110.dp
private val WIDEST = 560.dp
private val MARGIN = 16.dp
private val INSET = 20.dp

/**
 * The foot of the page: a faint "2 of 4 · 52%" over a hairline of progress, always there
 * and never loud.
 *
 * Press and hold it, or just slide along it, and it grows into a scrubber under the same
 * finger. It clicks from step to step ([Scrub]) and the book follows; let go to stay there,
 * or let go where you started and nothing moved. A tap toggles the controls, as a tap on
 * the page does.
 *
 * After any jump — the scrubber, the contents, a link, a search — "Back to 52%" sits in
 * the same line, to return to where you were reading. It leaves when it is used, or once
 * you have read on a few pages from where you landed.
 */
@Composable
internal fun ReaderFoot(
    total: Double,
    page: Int,
    pages: Int,
    paged: Boolean,
    color: Color,
    link: Color,
    returnTo: Double?,
    chapterAt: (Double) -> String,
    chapters: List<Double>,
    onTap: () -> Unit,
    onBack: () -> Unit,
    onScrubStart: () -> Unit,
    onScrub: (Double) -> Unit,
    onScrubEnd: (Double?) -> Unit,
    onSeek: (Double) -> Unit,
    modifier: Modifier = Modifier,
) {
    /** The place under the finger, while one has the scrubber. */
    var scrubbed by remember { mutableStateOf<Double?>(null) }
    val view = LocalView.current
    val feedback = remember(view) { ScrubFeedback(view) }
    val slop = LocalViewConfiguration.current.touchSlop
    val currentTotal by rememberUpdatedState(total)
    val currentChapters by rememberUpdatedState(chapters)
    val tap by rememberUpdatedState(onTap)
    val start by rememberUpdatedState(onScrubStart)
    val move by rememberUpdatedState(onScrub)
    val end by rememberUpdatedState(onScrubEnd)

    BoxWithConstraints(
        modifier
            .fillMaxWidth()
            // The system's back swipe from the edges must not take a scrub.
            .systemGestureExclusion()
            .pointerInput(Unit) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    // The foot is the middle of the row. Out at the sides a tap is a tap, but a
                    // slide is a page turn that began low, and there is no room to scrub.
                    val onFoot = abs(down.position.x - size.width / 2f) <= GRIP.toPx()
                    // Where it landed, even for a slide: sliding back there is back at the start.
                    val x = down.position.x
                    var slid = false
                    // True: lifted, a tap. False: moved. Null: held.
                    val lifted = withTimeoutOrNull(HOLD) {
                        while (true) {
                            val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: return@withTimeoutOrNull false
                            if (change.isConsumed) return@withTimeoutOrNull false // the way back took it
                            if (!change.pressed) return@withTimeoutOrNull true
                            val moved = change.position - down.position
                            if (moved.getDistance() > slop) {
                                slid = abs(moved.x) > abs(moved.y)
                                return@withTimeoutOrNull false
                            }
                        }
                        @Suppress("UNREACHABLE_CODE") false
                    }
                    if (lifted == true) {
                        tap()
                        return@awaitEachGesture
                    }
                    if (!onFoot || (lifted == false && !slid)) return@awaitEachGesture

                    // The scrubber, under the same finger.
                    val half = minOf(size.width.toFloat(), (WIDEST + MARGIN * 2).toPx()) / 2 - (MARGIN + INSET).toPx()
                    val middle = size.width / 2f
                    val scrub = Scrub(
                        from = currentTotal, x = x.toDouble(), left = (middle - half).toDouble(), right = (middle + half).toDouble(),
                        chapters = currentChapters, pitch = 7.dp.toPx().toDouble(),
                    )
                    feedback.caught()
                    scrubbed = scrub.total
                    start()
                    try {
                        while (true) {
                            val change = awaitPointerEvent().changes.firstOrNull { it.id == down.id } ?: break
                            if (!change.pressed) break
                            change.consume()
                            val step = scrub.move(change.position.x.toDouble()) ?: continue
                            feedback.moved(step == Scrub.Step.LANDMARK)
                            scrubbed = scrub.total
                            move(scrub.total)
                        }
                    } finally {
                        // A touch taken away by the system still lands where the finger was.
                        end(scrub.total)
                        scrubbed = null
                    }
                }
            }
            .semantics {
                contentDescription = "Position in the book"
                stateDescription = "${(total * 100).roundToInt()}%"
                progressBarRangeInfo = ProgressBarRangeInfo(total.toFloat(), 0f..1f)
                setProgress { value -> onSeek(value.toDouble()); true }
            },
        contentAlignment = Alignment.BottomCenter,
    ) {
        AnimatedContent(
            targetState = scrubbed != null,
            transitionSpec = { (fadeIn() + scaleIn(initialScale = 0.8f)) togetherWith (fadeOut() + scaleOut(targetScale = 0.8f)) },
            label = "foot",
        ) { scrubbing ->
            if (scrubbing) Scrubber(scrubbed ?: total, chapterAt(scrubbed ?: total))
            else Quiet(total, page, pages, paged, color, link, returnTo, onBack)
        }
    }
}

@Composable
private fun Quiet(total: Double, page: Int, pages: Int, paged: Boolean, color: Color, link: Color, returnTo: Double?, onBack: () -> Unit) {
    val faint = color.copy(alpha = 0.45f)
    Column(
        Modifier.padding(horizontal = 24.dp).padding(top = 8.dp, bottom = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(5.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
            AnimatedVisibility(returnTo != null, enter = fadeIn(), exit = fadeOut()) {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                    // A link in the line, not a floating button: it belongs to the page.
                    Row(
                        Modifier.clip(MaterialTheme.shapes.small).clickable(onClick = onBack).padding(vertical = 8.dp, horizontal = 2.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Icon(Icons.AutoMirrored.Rounded.Undo, null, tint = link, modifier = Modifier.size(14.dp))
                        Text(
                            "Back to ${((returnTo ?: 0.0) * 100).roundToInt()}%",
                            style = MaterialTheme.typography.labelSmall, fontWeight = FontWeight.SemiBold, color = link,
                        )
                    }
                    Text("·", style = MaterialTheme.typography.labelSmall, color = faint)
                }
            }
            Text(
                buildString {
                    if (paged && pages > 1) append("${page + 1} of $pages  ·  ")
                    append("${(total * 100).roundToInt()}%")
                },
                style = MaterialTheme.typography.labelSmall, color = faint, maxLines = 1,
            )
        }
        Track(total, color, Modifier.size(width = 96.dp, height = 2.dp))
    }
}

@Composable
private fun Scrubber(at: Double, chapter: String) {
    val scheme = MaterialTheme.colorScheme
    // Quick enough to be a step, not a glide, and there before the next one.
    val shown by animateFloatAsState(at.toFloat(), tween(90, easing = LinearOutSlowInEasing), label = "thumb")
    Surface(
        color = scheme.surfaceContainerHigh, shape = CircleShape, shadowElevation = 3.dp,
        modifier = Modifier.padding(horizontal = MARGIN).widthIn(max = WIDEST).fillMaxWidth(),
    ) {
        Column(Modifier.padding(horizontal = INSET, vertical = 10.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    chapter, style = MaterialTheme.typography.labelLarge, color = scheme.onSurfaceVariant,
                    maxLines = 1, overflow = TextOverflow.Ellipsis, modifier = Modifier.weight(1f),
                )
                Text(
                    "${(at * 100).roundToInt()}%", style = MaterialTheme.typography.labelLargeEmphasized,
                    modifier = Modifier.padding(start = 12.dp),
                )
            }
            BoxWithConstraints(Modifier.fillMaxWidth().height(20.dp), contentAlignment = Alignment.CenterStart) {
                Track(shown.toDouble(), scheme.primary, Modifier.fillMaxWidth().height(5.dp), emphasis = true)
                Box(
                    Modifier
                        .offset(x = maxWidth * shown - 10.dp)
                        .size(20.dp)
                        .clip(CircleShape)
                        .background(scheme.primary),
                )
            }
        }
    }
}

/** A line of progress: the whole book faint, the read part less so. */
@Composable
private fun Track(value: Double, color: Color, modifier: Modifier, emphasis: Boolean = false) {
    Box(modifier.clip(CircleShape).background(color.copy(alpha = if (emphasis) 0.18f else 0.12f))) {
        Box(
            Modifier
                .fillMaxWidth(value.toFloat().coerceIn(0.02f, 1f))
                .height(if (emphasis) 5.dp else 2.dp)
                .clip(CircleShape)
                .background(color.copy(alpha = if (emphasis) 0.85f else 0.38f)),
        )
    }
}
