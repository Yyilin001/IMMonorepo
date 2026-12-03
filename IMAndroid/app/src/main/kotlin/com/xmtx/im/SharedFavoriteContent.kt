package com.xmtx.im

import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.unit.dp
import com.xmtx.im.sharedsdk.*
import java.text.DateFormat
import java.util.Date
import kotlinx.collections.immutable.persistentListOf
import kotlinx.collections.immutable.toPersistentList
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay

private fun favoriteState(value: String) = when (value) {
    "pending" -> "待同步"
    "failed" -> "未能收藏，原消息已变化、不可读取或内容过大"
    else -> ""
}
private fun favoriteDate(ms: Long) = DateFormat.getDateTimeInstance().format(Date(ms))

@Composable internal fun SharedFavoritesContent(state: SharedAppState, model: SharedAppViewModel, open: (String) -> Unit, back: () -> Unit) {
    var rows by remember(state.generation) { mutableStateOf(persistentListOf<SharedFavoriteMessage>()) }
    var more by remember { mutableStateOf(false) }
    var pages by remember { mutableIntStateOf(1) }
    var refresh by remember { mutableIntStateOf(0) }
    var loading by remember { mutableStateOf(true) }
    var error by remember { mutableStateOf(false) }
    LaunchedEffect(state.generation, state.snapshot?.appliedSequence, pages, refresh) {
        loading = true; error = false
        try {
            val result = mutableListOf<SharedFavoriteMessage>()
            var hasMore = false
            for (index in 0 until pages) {
                val page = model.favorites(index > 0) ?: break
                result.addAll(page.messages); hasMore = page.hasMore
                if (!hasMore) break
            }
            rows = result.distinctBy { it.id }.toPersistentList()
            more = hasMore
        } catch (e: CancellationException) { throw e } catch (_: Exception) { error = true }
        finally { loading = false }
        if (rows.any { it.state == "pending" }) { delay(2000); refresh++ }
    }
    LazyColumn(Modifier.fillMaxSize().testTag("shared_favorites_list"), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item { TextButton(back) { Text("返回") }; Text("收藏", style = MaterialTheme.typography.titleLarge) }
        if (error) item { TextButton({ refresh++ }) { Text("读取失败，重试") } }
        if (!loading && !error && rows.isEmpty()) item { Text("暂无收藏。可在聊天消息上选择「收藏」。") }
        items(rows, key = { it.id }) { row ->
            ListItem(headlineContent = { Text(row.text.ifEmpty { row.attachments.joinToString("、") { it.name } }, maxLines = 2) },
                supportingContent = { Text(listOf(row.sourceName, favoriteDate(row.savedAtMS), favoriteState(row.state)).filter { it.isNotEmpty() }.joinToString(" · ")) },
                modifier = Modifier.testTag("shared_favorite_item_${row.id}").clickable { open(row.id) })
        }
        if (loading) item { CircularProgressIndicator() }
        if (more) item { TextButton({ pages++ }, enabled = !loading) { Text("加载更多收藏") } }
    }
}

@Composable internal fun SharedFavoriteDetail(state: SharedAppState, model: SharedAppViewModel, id: String, open: (String) -> Unit, back: () -> Unit) {
    var data by remember(id) { mutableStateOf<SharedFavoriteMessage?>(null) }
    var loaded by remember(id) { mutableStateOf(false) }
    var error by remember(id) { mutableStateOf(false) }
    var refresh by remember { mutableIntStateOf(0) }
    var confirm by remember { mutableStateOf(false) }
    LaunchedEffect(id, state.generation, state.snapshot?.appliedSequence, refresh) {
        try {
            data = model.favoriteDetail(id); loaded = true; error = false
            if (data?.state == "pending") { delay(2000); refresh++ }
        } catch (e: CancellationException) { throw e } catch (_: Exception) { error = true }
    }
    LazyColumn(Modifier.fillMaxSize().testTag("shared_favorite_detail"), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        item { TextButton(back) { Text("返回") }; Text("收藏详情", style = MaterialTheme.typography.titleLarge) }
        when {
            error -> item { TextButton({ refresh++ }) { Text("读取失败，重试") } }
            !loaded -> item { CircularProgressIndicator() }
            data == null -> item { Text("此收藏已移除") }
        }
        data?.let { message ->
            item { Text(message.senderName); Text(message.sourceName); Text("消息时间 ${favoriteDate(message.messageTimeMS)}")
                Text("收藏时间 ${favoriteDate(message.savedAtMS)}"); if (message.state != "saved") Text(favoriteState(message.state)) }
            message.replyPreview?.let { item { Text("↪ $it") } }
            if (message.text.isNotEmpty()) item {
                Text(buildAnnotatedString {
                    append(message.text)
                    for (entity in message.entities) {
                        if (entity.offset < 0 || entity.length <= 0 || entity.offset > length - entity.length) continue
                        val style = when (entity.kind) {
                            "bold" -> SpanStyle(fontWeight = FontWeight.Bold)
                            "italic" -> SpanStyle(fontStyle = FontStyle.Italic)
                            "code", "preformatted" -> SpanStyle(fontFamily = FontFamily.Monospace)
                            "link" -> SpanStyle(textDecoration = TextDecoration.Underline)
                            else -> continue
                        }
                        addStyle(style, entity.offset, entity.offset + entity.length)
                    }
                })
            }
            items(message.attachments) { file -> TextButton({ open(file.id) }, enabled = message.state == "saved" && !state.busy) { Text("${file.name} · ${file.byteCount} 字节") } }
            item { TextButton({ confirm = true }, enabled = !state.busy) { Text("删除这份收藏") } }
        }
    }
    if (confirm) AlertDialog(onDismissRequest = { confirm = false }, title = { Text("删除这份收藏？") },
        confirmButton = { TextButton({ confirm = false; model.deleteFavorite(id, back) }) { Text("删除") } },
        dismissButton = { TextButton({ confirm = false }) { Text("取消") } })
}

@Composable internal fun SharedFavoriteFile(state: SharedAppState, model: SharedAppViewModel, id: String, media: String, back: () -> Unit) {
    val selected = state.snapshot?.resource?.takeIf { it.favoriteID == id && it.selected?.id == media }
    val file = selected?.selected
    val generation by rememberUpdatedState(state.generation)
    var exportingFrom by remember { mutableStateOf<Long?>(null) }
    var exported by remember { mutableStateOf(false) }
    val save = rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument(file?.contentType ?: "application/octet-stream")) { uri ->
        if (exportingFrom == generation && uri != null) model.exportFavoriteResource(id, media, uri) { exported = true }
        exportingFrom = null
    }
    LaunchedEffect(id, media) { model.openFavoriteResource(id, media) }
    DisposableEffect(Unit) { onDispose { model.clearResources() } }
    val now = sharedDisplayTime()
    Column(Modifier.fillMaxSize(), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        TextButton(back) { Text("返回") }
        Text(file?.name ?: "收藏附件", style = MaterialTheme.typography.titleLarge)
        if (file != null) {
            Text("${file.contentType} · ${file.bytes} 字节")
            if (file.contentType.startsWith("image/") && file.bytes <= 2_097_152) {
                SharedAvatarImage(if (selected.expiresAtElapsed > now) selected.image else null, "shared_favorite_file_image")
                Button(model::previewFavoriteImage, enabled = !state.busy) { Text("查看图片") }
            }
            Button({ exportingFrom = generation; save.launch(file.name) }, enabled = !state.busy) { Text("保存到设备") }
            if (exported) Text("已保存到所选位置")
        } else if (!state.busy) TextButton({ model.openFavoriteResource(id, media) }) { Text("重新读取附件") }
    }
}
