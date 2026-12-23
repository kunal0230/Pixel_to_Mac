package com.beamline.app

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.core.content.ContextCompat
import androidx.documentfile.provider.DocumentFile
import com.beamline.app.core.TransferEngine
import com.beamline.app.ui.BeamlineAppUI
import com.beamline.app.ui.BeamlineViewModel
import com.beamline.app.ui.theme.BeamlineTheme
import java.io.File

class MainActivity : ComponentActivity() {
    private val viewModel: BeamlineViewModel by viewModels()

    private val notifPermission = registerForActivityResult(ActivityResultContracts.RequestPermission()) { }

    private val pickFiles = registerForActivityResult(ActivityResultContracts.OpenMultipleDocuments()) { uris ->
        if (!uris.isNullOrEmpty()) {
            viewModel.stageItemsForConfirmation(
                uris.map { TransferEngine.PendingUriItem(it, null) },
                fromShareSheet = false
            )
        }
    }

    private val pickFolder = registerForActivityResult(ActivityResultContracts.OpenDocumentTree()) { treeUri ->
        if (treeUri != null) {
            Thread {
                val root = DocumentFile.fromTreeUri(this, treeUri)
                val rootName = root?.name?.ifBlank { "Folder" } ?: "Folder"
                val collected = mutableListOf<TransferEngine.PendingUriItem>()
                fun collect(node: DocumentFile?, prefix: String) {
                    node?.listFiles()?.forEach { child ->
                        val childName = child.name ?: return@forEach
                        val rel = if (prefix.isEmpty()) childName else "$prefix/$childName"
                        if (child.isDirectory) collect(child, rel)
                        else collected.add(TransferEngine.PendingUriItem(child.uri, rel))
                    }
                }
                collect(root, rootName)
                if (collected.isNotEmpty()) {
                    viewModel.stageItemsForConfirmation(collected, fromShareSheet = false)
                }
            }.start()
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            notifPermission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }

        handleShareIntent(intent)

        setContent {
            BeamlineTheme {
                BeamlineAppUI(
                    vm = viewModel,
                    onPickFiles = { pickFiles.launch(arrayOf("*/*")) },
                    onPickFolder = { pickFolder.launch(null) }
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleShareIntent(intent)
    }

    private fun handleShareIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action ?: return
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return

        val uris = LinkedHashSet<Uri>()

        // 1) Read EXTRA_STREAM (modern + legacy APIs)
        if (action == Intent.ACTION_SEND) {
            val stream = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableExtra(Intent.EXTRA_STREAM)
            }
            if (stream != null) uris.add(stream)
        } else {
            val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            } else {
                @Suppress("DEPRECATION")
                intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
            }
            if (!list.isNullOrEmpty()) uris.addAll(list)
        }

        // 2) Always check ClipData too (Photos, Files, WhatsApp, Chrome frequently put URIs here!)
        intent.clipData?.let { clip ->
            for (i in 0 until clip.itemCount) {
                val u = clip.getItemAt(i)?.uri
                if (u != null) uris.add(u)
            }
        }

        // 3) Fallback for shared plain text / URLs
        if (uris.isEmpty()) {
            val text = intent.getStringExtra(Intent.EXTRA_TEXT)
            if (!text.isNullOrBlank()) {
                runCatching {
                    val shareDir = File(cacheDir, "beamline_shared_text").apply { mkdirs() }
                    val noteFile = File(shareDir, "shared_note_${System.currentTimeMillis()}.txt")
                    noteFile.writeText(text)
                    uris.add(Uri.fromFile(noteFile))
                }
            }
        }

        if (uris.isNotEmpty()) {
            viewModel.stageItemsForConfirmation(
                uris.map { TransferEngine.PendingUriItem(it, null) },
                fromShareSheet = true
            )
        }
    }
}
