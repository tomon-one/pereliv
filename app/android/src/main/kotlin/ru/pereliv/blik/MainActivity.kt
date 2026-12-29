package ru.pereliv.blik

import android.Manifest.permission
import android.app.Activity
import android.app.AlertDialog
import android.content.*
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Color
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.TransitionDrawable
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.SystemClock
import android.provider.Settings
import android.text.TextUtils
import android.view.*
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityNodeInfo.AccessibilityAction
import android.widget.*
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import org.json.JSONObject
import org.json.JSONArray

internal fun Context.playerIntent() = Intent().setClassName(this, "$packageName.MainActivity")

open class MainActivity : Activity(), ServiceConnection, Playback.Listener {
    private var service: Playback? = null
    private lateinit var screen: ThemeLayout
    private var look: Look? = null
    private var design: Appearance? = null
    private val labelColor get() = look?.text ?: Color.WHITE
    private lateinit var views:SwitchStrip
    private val accent get() = look?.accent ?: 0xff8ebcff.toInt()

    private var tips = true

    private fun updateTips() {
        fun Button.hint(text: CharSequence) { tooltipText = if (tips) text else null }
        elapsed.tooltipText = if (tips) ui(R.string.p_change_time_format) else null
        modes.hint(ui(R.string.p_settings_and_playback_mode))
        layout.hint(layout.contentDescription)
        library.hint(library.contentDescription)
        queue.hint(queue.contentDescription)
        shuffle.hint(ui(R.string.p_shuffle_tracks))
        repeat.hint(ui(R.string.p_change_repeat_mode))
        play.hint(ui(R.string.p_play_or_pause))
        previous.hint(ui(R.string.p_previous_track))
        next.hint(ui(R.string.p_next_track))
        sort.hint(ui(R.string.p_sort_tracks))
        lists.hint(ui(R.string.p_sort_tracks))
        source.tooltipText=if (tips) ui(R.string.p_choose_library_or_playlist) else null
    }

    override fun displayLook(data: JSONObject) {
        val enabled = data.getBoolean("tips")
        if (look == null || tips != enabled) {
            tips = enabled
            updateTips()
        }
        val theme = Look(this,data,look)
        val recolor = look?.dark != theme.dark
        if (recolor) displayedSeconds=-1
        if (prepared!=null) stopPreload()
        look = theme
        prepared=null
        if (recolor) {
            (small.drawable as? NoCover)?.recolor(theme.dark)
            (artwork.drawable as? NoCover)?.recolor(theme.dark)
        }
        screen.display(theme,design==null)
        theme.apply(screen)
        subtitle.setTextColor(theme.secondary)
        theme.inputField(query)
        source.compoundDrawables[2]?.let { arrow ->
            val chevron=theme.feedback(arrow)
            chevron.setTint(theme.secondary)
            if (chevron!==arrow) source.setCompoundDrawables(null,null,chevron,null)
        }
        design?.display(theme)
        for (i in 0 until grid.childCount) {
            val tile = grid.getChildAt(i) as Tile
            if (recolor) (tile.art.drawable as? NoCover)?.recolor(theme.dark)
            tile.highlight(tile.isActivated)
        }
        shuffle.setTextColor(if (shuffle.isActivated) accent else labelColor)
        repeat.setTextColor(if ((repeat.tag as? Int ?: 0)==0) labelColor else accent)
        seek.palette(theme.line,theme.scene)
        val state = service?.state
        if (design!=null || expanded || !theme.motion) seek.suspendFrames()
        else seek.running = state!=null && state.playing && !state.held && !state.outputLost
    }
    private var catalog: Catalog? = null
    private var items = emptyList<Track>()
    private var available = 0
    private var order = IntArray(0)
    private var showingQueue = false
    private var listIndex = -1
    private var sourceLoaded = false
    private val sourcePrefs by lazy { getPreferences(MODE_PRIVATE) }
    private lateinit var lists: Button
    private lateinit var source: TextView
    private var playlists = emptyList<Playlist>()
    private lateinit var query: EditText
    private lateinit var tools: LinearLayout
    private lateinit var sort: Button
    private lateinit var manage: Button
    private var adding = false
    private var matches: IntArray? = null
    private var searchId = 0
    private val visibleOrder: IntArray?
        get() = when {
            showingQueue -> order
            adding || listIndex < 0 -> matches
            else -> playlists.getOrNull(listIndex)?.tracks
        }
    private lateinit var grid: GridView
    private lateinit var library: Button
    private lateinit var queue: Button
    private lateinit var search: GlyphButton
    private lateinit var direction: GlyphButton
    private lateinit var heart: GlyphButton
    private var searching=false
    private lateinit var modes: Button
    private lateinit var label: TextView
    private lateinit var subtitle: TextView
    private lateinit var elapsed: TextView
    private lateinit var errors: Button
    private lateinit var play: GlyphButton
    private lateinit var previous: Button
    private lateinit var next: Button
    private lateinit var seek: Wave
    private lateinit var artwork: ImageView
    private lateinit var small: ImageView
    private lateinit var layout: Button
    private lateinit var shuffle: Button
    private lateinit var repeat: GlyphButton
    private var layoutOptions: Playback.Display? = null
    private var listening = false
    private var nowPlaying:android.app.Dialog?=null
    private var updatePlaying:((State)->Unit)?=null
    private var pausePlaying:(()->Unit)?=null
    private val expanded get()=nowPlaying!=null
    private var restore: Bundle? = null
    private var dragging = false
    private var selected = -1
    private var displayedSeconds = -1L
    private var displayedLength = -1L
    private var displayedSource = -1
    private val Int.dp get() = (this * resources.displayMetrics.density).toInt()
    private var libraryStart = 0
    private var libraryTop = 0
    private var back: OnBackInvokedCallback? = null

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun onBackPressed() {
        if (design!=null || expanded || showingQueue || listIndex >= 0 || listening || searching) leaveView() else super.onBackPressed()
    }

    private fun searchMode(on: Boolean) {
        searching=on
        source.visibility=if (on || adding) View.GONE else View.VISIBLE
        query.visibility=if (on || adding) View.VISIBLE else View.GONE
        search.isSelected=on
        if (on) {
            query.requestFocus()
            query.post {
                if (query.hasFocus()) getSystemService(android.view.inputmethod.InputMethodManager::class.java)
                    .showSoftInput(query,android.view.inputmethod.InputMethodManager.SHOW_IMPLICIT)
            }
        } else {
            query.text.clear()
            query.clearFocus()
            getSystemService(android.view.inputmethod.InputMethodManager::class.java)
                .hideSoftInputFromWindow(query.windowToken,0)
        }
        watchBack()
    }

    private fun leaveView() {
        design?.let { it.dismiss(true); return }
        when {
            expanded -> setView(listening, false)
            searching -> searchMode(false)
            adding -> show(list = listIndex)
            showingQueue || listIndex >= 0 -> show()
            else -> setView(false, false)
        }
    }

    private fun watchBack() {
        if (Build.VERSION.SDK_INT < 33) return
        val intercept = design!=null || expanded || showingQueue || listIndex >= 0 || listening || searching
        if (intercept == (back != null)) return
        if (intercept) {
            val callback = OnBackInvokedCallback { leaveView() }
            onBackInvokedDispatcher.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_DEFAULT, callback)
            back = callback
        } else {
            back?.let { onBackInvokedDispatcher.unregisterOnBackInvokedCallback(it) }
            back = null
        }
    }

    private var anchor = -1
    private var anchorTop = 0

    // GridView в сенсорном режиме может передать -1 в адаптер из setSelectionFromTop.
    // Сначала показываем запись, затем выравниваем уже измеренную строку.
    private fun scrollToRow(position: Int, top: Int) {
        anchor = position
        anchorTop = top
        grid.setSelection(position)
    }

    private fun arrange() {
        val first = grid.firstVisiblePosition
        val top = grid.getChildAt(0)?.top ?: 0
        grid.numColumns = if (listening) 1 else layoutOptions?.columns?.takeIf { it > 0 } ?: GridView.AUTO_FIT
        grid.adapter = adapter
        if (first in 0 until adapter.count) scrollToRow(first, top)
    }

    private fun setView(asRows: Boolean, full: Boolean) {
        if (!full) nowPlaying?.dismiss()
        if (listening != asRows) {
            listening = asRows
            layoutOptions?.let {
                if (it.listening != asRows) {
                    it.listening = asRows
                    service?.saveLayout("view", if (asRows) 1 else 0)
                }
            }
            arrange()
            service?.let { updateHeading(if (listIndex<0 || adding) it.librarySort else it.listSort) }
        }
        views.select(if (asRows) 1 else 0)
        if (look?.motion!=false && grid.isShown && !full) {
            grid.alpha=.25f
            grid.animate().alpha(1f).setDuration(220).start()
        }
        val wide = resources.configuration.orientation == android.content.res.Configuration.ORIENTATION_LANDSCAPE
        artwork.visibility = if (wide && asRows) View.VISIBLE else View.GONE
        if (full && !expanded) openPlaying()
        updateCover()
        watchBack()
    }

    private val seekEvents=object : SeekBar.OnSeekBarChangeListener {
        override fun onStartTrackingTouch(bar: SeekBar) { dragging = true }
        override fun onProgressChanged(bar: SeekBar, pos: Int, fromUser: Boolean) {
            if (fromUser) {
                (bar as Wave).userPosition(pos)
                if (!dragging) service?.send(Action.SEEK, pos.toLong())
            }
        }
        override fun onStopTrackingTouch(bar: SeekBar) {
            dragging = false
            service?.send(Action.SEEK, bar.progress.toLong())
        }
    }

    private fun openPlaying() {
        val theme=look ?: return
        val initial=service?.state ?: return
        val base=theme.back.first()
        val dialog=android.app.Dialog(this)
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        val page=object:LinearLayout(this) {
            override fun onMeasure(w:Int,h:Int) {
                // При первом замере ScrollView высота свободна. Размер ореола не должен
                // вытеснять кнопки за экран. Оставшееся место получит обложка.
                val height=if (MeasureSpec.getMode(h)==MeasureSpec.UNSPECIFIED)
                    MeasureSpec.makeMeasureSpec(minimumHeight,MeasureSpec.EXACTLY) else h
                super.onMeasure(w,height)
            }
        }.apply {
            orientation=LinearLayout.VERTICAL
            gravity=Gravity.CENTER_HORIZONTAL
            clipChildren=false
            setPadding(0,0,0,24.dp)
            setBackgroundColor(base)
        }
        val handle=FrameLayout(this).apply {
            contentDescription=ui(R.string.p_collapse)
            setOnClickListener { dialog.dismiss() }
            addView(View(context).apply {
                background=android.graphics.drawable.GradientDrawable().apply {
                    setColor(theme.text and 0xffffff or 0x66000000)
                    cornerRadius=2.dp.toFloat()
                }
            },FrameLayout.LayoutParams(32.dp,4.dp,Gravity.CENTER))
        }
        page.addView(handle,-1,36.dp)
        val upcoming=TextView(this).apply {
            textSize=13f
            alpha=.74f
            setSingleLine()
            ellipsize=TextUtils.TruncateAt.END
            setPadding(24.dp,0,24.dp,0)
        }
        page.addView(upcoming,-1,32.dp)
        val art=ImageView(this).apply {
            scaleType=ImageView.ScaleType.CENTER_CROP
            background=android.graphics.drawable.GradientDrawable().apply {
                cornerRadius=20.dp.toFloat()
                setColor(theme.panel)
            }
            clipToOutline=true
            contentDescription=ui(R.string.p_full_size_cover)
            setOnClickListener { dialog.dismiss() }
            setOnLongClickListener { currentMenu() }
        }
        val halo=View(this).apply {
            alpha=.6f
            scaleX=.97f
            scaleY=.97f
            background=ColorDrawable(Color.TRANSPARENT)
        }
        val picture=object:FrameLayout(this) {
            init { clipChildren=false }
            override fun onMeasure(w:Int,h:Int) {
                val side=minOf(MeasureSpec.getSize(w)-76.dp,MeasureSpec.getSize(h)-28.dp).coerceAtLeast(1)
                art.layoutParams.apply { width=side; height=side }
                halo.layoutParams.apply { width=(side*1.12f*52/32).toInt(); height=width }
                super.onMeasure(w,h)
            }
        }
        picture.addView(halo,FrameLayout.LayoutParams(-1,-1,Gravity.CENTER))
        picture.addView(art,FrameLayout.LayoutParams(-1,-1,Gravity.CENTER))
        page.addView(picture,LinearLayout.LayoutParams(-1,0,1f))
        val wave=CoverWave(this,theme.line)
        page.addView(wave,LinearLayout.LayoutParams(-1,40.dp).apply { setMargins(24.dp,16.dp,24.dp,12.dp) })
        val caption=LinearLayout(this).apply {
            gravity=Gravity.CENTER_VERTICAL
            setPadding(24.dp,0,16.dp,0)
        }
        val lines=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL }
        val title=TextView(this).apply {
            textSize=20f
            setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
            maxLines=2
            ellipsize=TextUtils.TruncateAt.END
        }
        val details=TextView(this).apply {
            textSize=14f
            alpha=.7f
            setSingleLine()
            ellipsize=TextUtils.TruncateAt.END
        }
        lines.addView(title)
        lines.addView(details)
        lines.setOnLongClickListener { currentMenu() }
        caption.addView(lines,LinearLayout.LayoutParams(0,-2,1f))
        val like=glyph(caption,heart.symbol,ui(R.string.favorite_name)) { heart.callOnClick() }
        like.large=true
        page.addView(caption)
        val progress=Wave(this).apply {
            palette(theme.line,null)
            contentDescription=ui(R.string.p_position)
            setOnSeekBarChangeListener(seekEvents)
            onCoverFrame={ step,level ->
                wave.pulse(level)
                if (running) {
                    halo.alpha=.6f+.3f*step
                    halo.scaleX=.97f+.05f*step
                    halo.scaleY=halo.scaleX
                }
            }
        }
        page.addView(progress,LinearLayout.LayoutParams(-1,36.dp).apply { setMargins(14.dp,6.dp,14.dp,0) })
        val time=TextView(this).apply {
            gravity=Gravity.END
            setPadding(0,0,24.dp,0)
            alpha=.72f
            setOnClickListener { elapsed.performClick(); text=elapsed.text }
        }
        page.addView(time,-1,32.dp)
        val keys=LinearLayout(this).apply { setPadding(12.dp,0,12.dp,0) }
        val controls=listOf(shuffle,previous,play,next,repeat).map {
            val original=it as GlyphButton
            val copy=glyph(keys,if (original.disc) R.drawable.panel_play else original.symbol,original.contentDescription.toString(),true) { original.callOnClick() }
            copy.large=true
            copy to original
        }
        page.addView(keys,-1,68.dp)
        theme.apply(page)
        val scroll=ScrollView(this).apply {
            isFillViewport=true
            isVerticalScrollBarEnabled=false
            page.minimumHeight=480.dp
            addView(page)
        }
        var start=0f
        val drag=View.OnTouchListener { view,event ->
            when(event.actionMasked) {
                MotionEvent.ACTION_DOWN -> { start=event.rawY; false }
                MotionEvent.ACTION_MOVE -> {
                    val dy=(event.rawY-start).coerceAtLeast(0f)
                    if (dy>8.dp) {
                        scroll.requestDisallowInterceptTouchEvent(true)
                        view.cancelLongPress()
                        scroll.translationY=dy
                    }
                    false
                }
                else -> {
                    val moved=scroll.translationY>0f
                    if (event.actionMasked==MotionEvent.ACTION_UP && scroll.translationY>60.dp) dialog.dismiss()
                    else if (moved) scroll.animate().translationY(0f).setDuration(if (theme.motion) 140 else 0).start()
                    if (moved) view.isPressed=false
                    moved
                }
            }
        }
        handle.setOnTouchListener(drag)
        art.setOnTouchListener(drag)
        var lastOrder:IntArray?=null
        var lastRepeat=-1
        var lastAlbum:String?=null
        var lastSecond=-1L
        fun View.fadeTo(next:Drawable) {
            val old=background
            background=if (theme.motion && old!=null) {
                val from=if (old is TransitionDrawable) old.getDrawable(1) else old
                TransitionDrawable(arrayOf(from,next)).apply {
                    isCrossFadeEnabled=true
                    startTransition(600)
                }
            } else next
        }
        fun showGlow(image:Bitmap?,color:Int) {
            val tint=android.animation.ArgbEvaluator().evaluate(.38f,base,color) as Int
            page.fadeTo(GradientDrawable(GradientDrawable.Orientation.TOP_BOTTOM,intArrayOf(tint,base)))
            halo.fadeTo(if (image==null) ColorDrawable(Color.TRANSPARENT) else BitmapDrawable(resources,image))
        }
        fun bind(state:State) {
            val track=items.getOrNull(state.index) ?: return
            val changed=art.tag!==track
            if (changed || lastOrder!==order || lastRepeat!=state.repeat) {
                lastOrder=order
                lastRepeat=state.repeat
                val at=order.indexOf(state.index)
                val following=when {
                    state.repeat==2 -> state.index
                    at<0 -> null
                    at<order.lastIndex -> order[at+1]
                    state.repeat==1 -> order.firstOrNull()
                    else -> null
                }?.let { items.getOrNull(it) }
                upcoming.text=if (following==null) "" else ui(R.string.p_next, following.title)+
                    (if (following.artist.isBlank()) "" else " — "+following.artist)
            }
            if (changed) {
                art.tag=track
                title.text=track.title
                val previous=when (val old=art.drawable) {
                    is android.graphics.drawable.TransitionDrawable -> old.getDrawable(1)
                    else -> old
                }
                val preview=(small.drawable as? BitmapDrawable)?.bitmap?.takeIf { small.tag===track }
                val next=if (preview!=null) android.graphics.drawable.BitmapDrawable(resources,preview)
                    else NoCover(track.title,theme.dark)
                if (previous!=null && theme.motion) {
                    art.setImageDrawable(android.graphics.drawable.TransitionDrawable(arrayOf(previous,next)).apply {
                        startTransition(250)
                    })
                } else art.setImageDrawable(next)
                fun illuminate(bitmap:Bitmap) {
                    service?.glow(bitmap,halo) { image,color ->
                        if (art.tag===track && nowPlaying===dialog) showGlow(image,color)
                    }
                }
                if (preview!=null) illuminate(preview)
                else {
                    service?.cancelCover(halo)
                    showGlow(null,base)
                }
                service?.cover(track,art,true) { bitmap ->
                    if (art.tag===track && nowPlaying===dialog) {
                        if (preview==null) illuminate(bitmap)
                        if (theme.motion) {
                            val before=previous ?: next
                            val after=android.graphics.drawable.BitmapDrawable(resources,bitmap)
                            art.setImageDrawable(android.graphics.drawable.TransitionDrawable(arrayOf(before,after)).apply {
                                startTransition(250)
                            })
                        } else art.setImageBitmap(bitmap)
                    }
                }
                if (theme.motion) {
                    lines.translationY=12.dp.toFloat()
                    lines.alpha=.15f
                    lines.animate().translationY(0f).alpha(1f).setDuration(260).start()
                }
            }
            val album=service?.currentAlbum.orEmpty()
            if (changed || lastAlbum!=album) {
                lastAlbum=album
                details.text=listOf(track.artist,album).filter { it.isNotBlank() }.joinToString(" · ")
            }
            like.symbol=heart.symbol
            like.contentDescription=heart.contentDescription
            like.isEnabled=heart.isEnabled
            for ((copy,original) in controls) {
                copy.symbol=original.symbol
                copy.contentDescription=original.contentDescription
                copy.isActivated=original.isActivated
                copy.isEnabled=original.isEnabled
            }
            val moving=resumed && theme.motion && state.playing && !state.held && !state.outputLost
            progress.running=moving
            if (!dragging) {
                if (progress.max!=state.duration.toInt()) progress.max=state.duration.toInt()
                progress.position(state.position.toInt(),state.level,changed || lastSecond!=displayedSeconds)
                if (changed || lastSecond!=displayedSeconds) time.text=elapsed.text
                lastSecond=displayedSeconds
            }
        }
        dialog.setContentView(scroll)
        dialog.window?.apply {
            setBackgroundDrawable(ColorDrawable(base))
            setWindowAnimations(if (theme.motion) R.style.BlikSheet else 0)
            setLayout(-1,-1)
        }
        nowPlaying=dialog
        pausePlaying=progress::suspendFrames
        updatePlaying=::bind
        seek.suspendFrames()
        seek.strip.visibility=View.INVISIBLE
        dialog.setOnDismissListener {
            progress.suspendFrames()
            service?.cancelCover(art)
            service?.cancelCover(halo)
            art.tag=null
            if (nowPlaying===dialog) {
                updatePlaying=null
                pausePlaying=null
                nowPlaying=null
                dragging=false
                seek.strip.visibility=View.VISIBLE
                watchBack()
                if (resumed && !isDestroyed) refresh()
            }
        }
        bind(initial)
        dialog.show()
    }

    private fun updateCover() {
        val item = items.getOrNull(selected)
        fun bind(view: ImageView, track: Track?, large: Boolean) {
            if (view.tag === track) return
            view.tag = track
            if (track == null) {
                service?.cancelCover(view)
                view.setImageDrawable(null)
                return
            }
            val cached = service?.cover(track, view, large) { bitmap ->
                if (view.tag === track) view.setImageBitmap(bitmap)
            }
            if (cached != null) view.setImageBitmap(cached)
            else view.setImageDrawable(NoCover(track.title, look?.dark ?: true))
        }
        bind(small, item, false)
        bind(artwork, item?.takeIf { artwork.visibility == View.VISIBLE }, true)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        restore?.let { outState.putAll(it) }
        outState.putBoolean("askingMusic", askingMusic)
        outState.putString("openAudio", openAudio?.toString())
        outState.putString("journalUri", journalUri?.toString())
        outState.putString("playlistFile", playlistFile)
        outState.putString("coverList", coverList)
        outState.putString("coverUri", coverUri?.toString())
        outState.putInt("settingsTab", design?.activePage ?: settingsTab)
        outState.putString("transferUri", collection?.first?.toString())
        outState.putBoolean("importing", collection?.second == true)
        if (restore != null || !sourceLoaded) return
        outState.putString("query", query.text.toString())
        outState.putBoolean("adding", adding)
        outState.putBoolean("queue", showingQueue)
        outState.putString("list", playlists.getOrNull(listIndex)?.name)
        outState.putBoolean("listening", listening)
        outState.putBoolean("expanded", expanded)
        outState.putInt("first", grid.firstVisiblePosition)
        outState.putInt("offset", grid.getChildAt(0)?.top ?: 0)
        outState.putInt("library", libraryStart)
        outState.putInt("libraryTop", libraryTop)
    }

    private inner class Tile(val row: Boolean, private val drawerHeight:Int=0) : LinearLayout(this@MainActivity) {
        private var captions = 0
        private var gridHeight = 0
        fun fitGrid(height: Int) {
            if (row || gridHeight == height) return
            gridHeight = height
            art.forceLayout()
            forceLayout()
        }
        val art = object : ImageView(context) {
            override fun onMeasure(width: Int, height: Int) {
                val side = MeasureSpec.getSize(width)
                // Даже в альбомном режиме под обложкой должны помещаться обе подписи.
                val room = (gridHeight - captions - grid.paddingTop - this@Tile.paddingTop -
                    title.paddingTop - grid.paddingBottom).coerceAtLeast(36.dp)
                setMeasuredDimension(side, if (row) side else minOf(side, room))
            }
        }
        val title = TextView(context)
        val artist = TextView(context)
        val number = if (row) TextView(context) else null
        val length = if (row) TextView(context) else null

        init {
            orientation = if (row) HORIZONTAL else VERTICAL
            gravity = Gravity.CENTER_VERTICAL
            val height = (if (drawerHeight>0) drawerHeight else layoutOptions?.row ?: 56).dp
            val pad = 8.dp
            setPadding(8.dp,pad,8.dp,if (row) pad else 16.dp)
            art.scaleType=ImageView.ScaleType.CENTER_CROP
            art.clipToOutline=true
            art.background=android.graphics.drawable.GradientDrawable().apply {
                cornerRadius=8.dp.toFloat()
                setColor(0x10808080)
            }
            number?.let {
                it.gravity=Gravity.END or Gravity.CENTER_VERTICAL
                it.textSize=11f
                it.setSingleLine()
                addView(it,LinearLayout.LayoutParams(-2,-2).apply { marginEnd=9.dp })
            }
            addView(art, if (row) height - 2 * pad else -1, -2)
            title.setSingleLine()
            title.ellipsize = TextUtils.TruncateAt.END
            title.textSize = 13f
            if (!row) title.setPadding(0,7.dp,0,0)
            artist.setSingleLine()
            artist.ellipsize = TextUtils.TruncateAt.END
            artist.textSize = 12f
            captions = title.paint.fontMetricsInt.let { it.bottom - it.top } +
                artist.paint.fontMetricsInt.let { it.bottom - it.top }
            // Сжатые строки выбирает пользователь. Крупный шрифт увеличивает обычную строку.
            val compact = row && drawerHeight==0 && height<52.dp && height-2*pad<captions
            val labels = if (!row) this else LinearLayout(context).apply {
                orientation = if (compact) HORIZONTAL else VERTICAL
                setPadding(12.dp, 0, 0, 0)
                this@Tile.addView(this, LinearLayout.LayoutParams(0, -2, 1f))
            }
            if (compact) {
                artist.setPadding(8.dp, 0, 0, 0)
                labels.addView(title, LinearLayout.LayoutParams(0, -2, 3f))
                labels.addView(artist, LinearLayout.LayoutParams(0, -2, 2f))
            } else {
                labels.addView(title)
                labels.addView(artist)
            }
            length?.let {
                it.textSize=12f
                it.setPadding(8.dp,0,0,0)
                addView(it)
            }
            art.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            title.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            artist.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }

        fun highlight(current: Boolean) {
            if (isActivated!=current) title.setTypeface(android.graphics.Typeface.DEFAULT,
                if (current) android.graphics.Typeface.BOLD else android.graphics.Typeface.NORMAL)
            isActivated = current
            val secondary=look?.secondary ?: labelColor
            number?.setTextColor(secondary)
            length?.setTextColor(secondary)
            title.setTextColor(labelColor)
            artist.setTextColor(secondary)
            if (!row) {
                if (current) {
                    val mark=PlayingMark(resources.displayMetrics.density,look?.line ?: intArrayOf(accent,accent))
                    art.foreground=mark
                    seek.marker=mark
                } else {
                    if (seek.marker===art.foreground) seek.marker=null
                    art.foreground=null
                }
            }
            if (row && current) {
                val bg=android.graphics.drawable.GradientDrawable().apply {
                    cornerRadius=8.dp.toFloat()
                    setColor(if (look?.dark==false) 0x18000000 else 0x19ffffff)
                }
                background=if (drawerHeight!=0) bg else {
                    val edge=android.graphics.drawable.GradientDrawable(
                        android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,
                        look?.line ?: intArrayOf(accent,accent)
                    ).apply {cornerRadius=2.dp.toFloat()}
                    android.graphics.drawable.LayerDrawable(arrayOf(bg,edge)).apply {
                        setLayerInset(0,0,3.dp,0,3.dp)
                        setLayerSize(1,2.dp,22.dp)
                        setLayerGravity(1,Gravity.START or Gravity.CENTER_VERTICAL)
                    }
                }
            } else background=null
        }

        // GridView добавляет действия после разметки самой плитки. Сохраняем координаты ячейки.
        override fun createAccessibilityNodeInfo(): AccessibilityNodeInfo {
            val info = super.createAccessibilityNodeInfo()
            val item = art.tag as? Track ?: return info
            if (drawerHeight>0) {
                info.contentDescription=item.title+" · "+item.artist
                return info
            }
            val position = grid.getPositionForView(this)
            if (position !in 0 until adapter.count) return info
            info.contentDescription = buildString {
                if (isActivated) append(ui(R.string.p_current_track))
                append(item.title)
                if (item.artist.isNotBlank()) append(", ").append(item.artist)
            }
            info.isClickable = true
            info.addAction(AccessibilityAction(AccessibilityNodeInfo.ACTION_CLICK, ui(R.string.p_play_label)))
            val visible = visibleOrder
            info.isLongClickable = true
            info.addAction(AccessibilityAction(AccessibilityNodeInfo.ACTION_LONG_CLICK, ui(R.string.p_track_menu)))
            if (!adding && query.text.isBlank()) {
                if (position > 0) info.addAction(AccessibilityAction(R.id.move_earlier, ui(R.string.p_move_up)))
                if (position < (visible?.lastIndex ?: available-1)) info.addAction(AccessibilityAction(R.id.move_later, ui(R.string.p_move_down)))
            }
            return info
        }

        override fun performAccessibilityAction(action: Int, arguments: Bundle?): Boolean {
            if (drawerHeight>0) return super.performAccessibilityAction(action,arguments)
            when (action) {
                AccessibilityNodeInfo.ACTION_CLICK, AccessibilityNodeInfo.ACTION_LONG_CLICK,
                R.id.move_earlier, R.id.move_later -> {
                    val at = grid.getPositionForView(this)
                    if (at !in 0 until adapter.count || art.tag !== adapter.getItem(at)) return false
                    return when (action) {
                        AccessibilityNodeInfo.ACTION_CLICK -> grid.performItemClick(this, at, adapter.getItemId(at))
                        AccessibilityNodeInfo.ACTION_LONG_CLICK -> {
                            trackMenu(trackIndex(at))
                            true
                        }
                        else -> move(at, if (action == R.id.move_earlier) at - 1 else at + 1)
                    }
                }
            }
            return super.performAccessibilityAction(action, arguments)
        }
    }

    private var gridHeight = 0
    private val adapter = object : BaseAdapter() {
        override fun getCount() = visibleOrder?.size ?: available
        override fun getItem(position: Int) = items[trackIndex(position)]
        override fun getItemId(position: Int) = trackIndex(position).toLong()
        override fun getView(position: Int, old: View?, parent: ViewGroup): View {
            val tile = (old as? Tile)?.takeIf { it.row == listening } ?: Tile(listening)
            tile.fitGrid(gridHeight)
            bindTile(tile,trackIndex(position),position)
            return tile
        }
    }

    private fun bindTile(tile:Tile,index:Int,position:Int) {
        val item = items[index]
        tile.art.tag = item
        val cover = service?.cover(item, tile.art, rowPixels = tile.art.layoutParams.width) { bitmap ->
            if (tile.art.tag === item) tile.art.setImageBitmap(bitmap)
        }
        if (cover == null) tile.art.setImageDrawable(NoCover(item.title, look?.dark ?: true))
        else tile.art.setImageBitmap(cover)
        tile.number?.takeIf { it.visibility==View.VISIBLE }?.let {
            val digits=if (adapter.count<1000) 3 else adapter.count.toString().length
            if (it.tag!=digits) {
                it.tag=digits
                it.minWidth=kotlin.math.ceil(it.paint.measureText("0".repeat(digits))).toInt()
            }
            it.text=(position+1).toString()
        }
        tile.length?.text=clock(item.seconds)
        tile.title.text = item.title
        tile.artist.text = item.artist
        tile.highlight(selected == index)
    }

    private fun trackIndex(position: Int) = visibleOrder?.get(position) ?: position

    private class Drag(val source:AbsListView, val order:IntArray?, val items:List<Track>, val from:Int)

    private fun dragShadow(tile:View):View.DragShadowBuilder {
        val theme=look ?: return View.DragShadowBuilder(tile)
        val card=android.graphics.drawable.GradientDrawable().apply {
            cornerRadius=10.dp.toFloat()
            setColor(theme.panel)
            setStroke(1.dp,theme.divider)
            setBounds(0,0,tile.width,tile.height)
        }
        return object:View.DragShadowBuilder(tile) {
            override fun onDrawShadow(canvas:android.graphics.Canvas) {
                card.draw(canvas)
                super.onDrawShadow(canvas)
            }
        }
    }

    private fun AbsListView.acceptTracks(order:()->IntArray?, drop:(Int,Int)->Boolean) {
        setOnDragListener { _, event ->
            val drag=event.localState as? Drag ?: return@setOnDragListener false
            if (drag.source!==this || drag.order!==order() || drag.items!==items) return@setOnDragListener false
            if (event.action==DragEvent.ACTION_DRAG_LOCATION) {
                when {
                    event.y<32.dp -> smoothScrollBy(-64.dp,160)
                    event.y>height-32.dp -> smoothScrollBy(64.dp,160)
                }
            }
            if (event.action!=DragEvent.ACTION_DROP) return@setOnDragListener true
            val to=pointToPosition(event.x.toInt(),event.y.toInt())
            to in 0 until count && drag.from in 0 until count && drop(drag.from,to)
        }
    }

    private fun move(from: Int, to: Int): Boolean {
        val player = service ?: return false
        if (query.text.isNotBlank() || adding || from !in 0 until adapter.count || to !in 0 until adapter.count || from == to) return false
        if (!showingQueue && listIndex < 0) player.collection("move", from, to)
        else player.send(if (showingQueue) Action.MOVE else Action.MOVE_IN_LIST, from.toLong(), to, listIndex)
        return true
    }

    private fun rememberLibrary() {
        libraryStart = if (anchor >= 0) anchor else grid.firstVisiblePosition
        libraryTop = if (anchor >= 0) anchorTop else grid.getChildAt(0)?.top ?: grid.paddingTop
    }

    private fun saveBrowsePlaylist() {
        if (!sourceLoaded || showingQueue) return
        val name = playlists.getOrNull(listIndex)?.name
        if (sourcePrefs.getString("browsePlaylist", null) != name)
            sourcePrefs.edit().putString("browsePlaylist", name).apply()
    }

    private fun show(showQueue: Boolean = false, list: Int = -1, add: Boolean = false, remember: Boolean = true) {
        val wasLibrary = !showingQueue && listIndex < 0
        val libraryVisible = !showQueue && list < 0
        if (wasLibrary && !libraryVisible && matches == null) rememberLibrary()
        if (expanded) setView(listening, false)
        showingQueue = showQueue
        listIndex = list
        adding = add && list >= 0
        if (remember) saveBrowsePlaylist()
        if (query.text.isNotEmpty()) query.text.clear()
        if (searching) searchMode(false)
        source.visibility = if (adding) View.GONE else View.VISIBLE
        source.maxWidth=(resources.displayMetrics.widthPixels-(if (list<0) 48 else 120).dp).coerceAtLeast(92.dp)
        query.visibility = if (adding) View.VISIBLE else View.GONE
        query.hint = if (adding) ui(R.string.p_add_tracks) else ui(R.string.p_search_library)
        manage.visibility = if (list >= 0) View.VISIBLE else View.GONE
        manage.text = if (adding) ui(R.string.p_done) else ui(R.string.p_actions)
        watchBack()
        views.select(if (listening) 1 else 0)
        source.text=if (list==0) ui(R.string.favorite_name) else playlists.getOrNull(list)?.name ?: if (showQueue) ui(R.string.p_queue) else ui(R.string.p_library)
        service?.let { updateHeading(if (listIndex<0 || adding) it.librarySort else it.listSort) }
        adapter.notifyDataSetChanged()
        if (adapter.count == 0) return
        if (!wasLibrary && libraryVisible && libraryStart in 0 until available) {
            scrollToRow(libraryStart, libraryTop)
        } else {
            val at = visibleOrder?.indexOf(selected) ?: selected
            scrollToRow(if (at in 0 until adapter.count) at else 0, 0)
        }
    }

    private fun showMatches(ids: IntArray?) {
        // GridView при notifyDataSetChanged сохраняет номер строки из прежней выдачи
        // поверх setSelection. Меняем источник целиком только на границе поиска.
        val switching = (matches == null) != (ids == null)
        matches = ids
        if (switching) grid.adapter = adapter else adapter.notifyDataSetChanged()
        if (adapter.count == 0) return
        if (ids != null) scrollToRow(0, grid.paddingTop)
        else if (!adding && !showingQueue && listIndex < 0) {
            scrollToRow(libraryStart.coerceIn(0, available - 1), libraryTop)
        }
    }

    private fun filterLibrary() {
        val id = ++searchId
        val term = query.text.toString().trim()
        if (term.isEmpty()) {
            if (matches != null) showMatches(null)
            return
        }
        if (!adding && matches == null) rememberLibrary()
        query.postDelayed({
            if (!isDestroyed && id == searchId) service?.search(term) { ids ->
                if (!isDestroyed && id == searchId) showMatches(ids)
            }
        }, 65)
    }

    private fun updateHeading(ordering:String) {
        direction.symbol=if (ordering.startsWith("-"))
            R.drawable.panel_arrow_down else R.drawable.panel_arrow_up
        val heading=when (ordering.removePrefix("-")) {
            "title" -> ui(R.string.p_title)
            "album" -> ui(R.string.p_album)
            "added" -> ui(R.string.p_added)
            "own" -> ui(R.string.p_custom_order)
            else -> if (resources.configuration.screenWidthDp<400) ui(R.string.p_artist) else ui(R.string.p_artist_label)
        }
        if (lists.text!=heading || lists.tag!=listening) {
            lists.text=heading
            lists.tag=listening
            lists.contentDescription=ui(R.string.p_sort_by, heading)
        }
    }

    private fun sortMenu() {
        val player = service ?: return
        val list = if (adding) -1 else listIndex
        val current = if (list >= 0) player.listSort else player.librarySort
        val by = current.removePrefix("-")
        val keys=listOf("title","artist","album","added","own")
        val labels=listOf(ui(R.string.p_title),ui(R.string.p_artist_label),ui(R.string.p_album),ui(R.string.p_date_added),ui(R.string.p_custom_order))
        look?.menu(lists,labels,keys.indexOf(by)) { i ->
            if (keys[i]!=by) player.collection("sort",list,0,keys[i])
        }
    }

    private fun promptList(op: String, row:Int=-1, created:(()->Unit)?=null) {
        val player = service ?: return
        val list = listIndex
        val chosen=items.getOrNull(row)
        val field = EditText(this).apply {
            look?.inputField(this)
            hint = ui(R.string.p_title)
            setSingleLine()
            if (op == "rename") setText(playlists[list].name)
        }
        panelDialog(this,look).setTitle(if (op == "rename") ui(R.string.p_rename) else ui(R.string.p_new_playlist))
            .setView(FrameLayout(this).apply {
                setPadding(16.dp,8.dp,16.dp,8.dp)
                addView(field,-1,-2)
            }).setPositiveButton(ui(R.string.p_save)) { _, _ ->
                if (row>=0 && items.getOrNull(row)!==chosen) {
                    Toast.makeText(this,ui(R.string.p_library_changed),Toast.LENGTH_SHORT).show()
                    return@setPositiveButton
                }
                player.collection(op, list, row, field.text.toString()) {
                    if (op != "rename" && service === player && !isDestroyed) {
                        if (created!=null) created() else show(list = player.playlists.lastIndex)
                    }
                }
            }.setNegativeButton(ui(R.string.p_cancel), null).show()
    }

    private fun manageList() {
        val player = service ?: return
        val index = listIndex
        val list = playlists.getOrNull(index) ?: return
        val actions=linkedMapOf<String,()->Unit>()
        fun option(text: String, run: () -> Unit) {
            actions[text]=run
        }
        option(ui(R.string.p_add_tracks_action)) { show(list = index, add = true) }
        option(ui(R.string.p_export_m3u_m3u8)) { selectCollection(false, list.name) }
        if (index > 0) {
            option(ui(R.string.p_rename_action)) { promptList("rename") }
            option(ui(R.string.p_choose_cover)) {
                choosePicture(list.name) { Toast.makeText(this, it, Toast.LENGTH_LONG).show() }
            }
            if (list.cover != null) option(ui(R.string.p_restore_collage)) { player.collection("cover", index) }
            option(ui(R.string.p_delete_playlist)) {
                panelDialog(this,look).setTitle(ui(R.string.p_delete_playlist_confirm, list.name))
                    .setMessage(ui(R.string.p_files_will_stay_in_your_library))
                    .setPositiveButton(ui(R.string.p_delete)) { _, _ ->
                        if (playlists.getOrNull(index) === list) player.collection("delete", index) {
                            if (!isDestroyed) show()
                        }
                    }.setNegativeButton(ui(R.string.p_cancel), null).show()
            }
        }
        look?.menu(manage,actions.keys.toList(),end=true,destructive=if (index>0) actions.size-1 else -1) { actions.values.elementAt(it)() }
    }

    private var drawer: android.app.Dialog?=null
    private var drawerTab=0
    private var refreshDrawer:(()->Unit)?=null
    private var drawerProgress:ProgressLine?=null

    private fun trackSummary(ids:IntArray, first:Int=0):String {
        val count=ids.size-first
        val tracks=Ui.resources.getQuantityString(R.plurals.track_count, count, count)
        if (count==0) return tracks
        var seconds=0L
        for (i in first until ids.size) seconds+=items.getOrNull(ids[i])?.seconds ?: 0
        val minutes=(seconds+30)/60
        val time=if (minutes>=60) ui(R.string.p_time_h_min, minutes/60, minutes%60) else ui(R.string.p_time_min, minutes)
        return "$tracks · ${time.replace(' ','\u00a0')}"
    }

    private fun playlistRow(position:Int, old:View?, theme:Look, track:Int?=null):LinearLayout {
        val row=old as? LinearLayout ?: LinearLayout(this).apply {
            gravity=Gravity.CENTER_VERTICAL
            minimumHeight=64.dp
            addView(ImageView(context).apply {
                background=android.graphics.drawable.GradientDrawable().apply {
                    cornerRadius=7.dp.toFloat()
                    setColor(theme.text and 0xffffff or 0x10_000000)
                }
                clipToOutline=true
            },48.dp,48.dp)
            addView(LinearLayout(context).apply {
                orientation=LinearLayout.VERTICAL
                setPadding(12.dp,0,8.dp,0)
                addView(TextView(context).apply {
                    textSize=14f
                    maxLines=1
                    ellipsize=TextUtils.TruncateAt.END
                    setTextColor(theme.text)
                })
                addView(TextView(context).apply {
                    textSize=12f
                    setTextColor(theme.secondary)
                })
            },LinearLayout.LayoutParams(0,-2,1f))
        }
        val picture=row.getChildAt(0) as ImageView
        val labels=row.getChildAt(1) as LinearLayout
        val text=labels.getChildAt(0) as TextView
        val summary=labels.getChildAt(1) as TextView
        val entry=if (position>0) playlists[position] else null
        row.tag=entry
        text.text=entry?.name ?: ui(R.string.p_new_playlist)
        if (track!=null) {
            row.setPadding(16.dp,0,16.dp,0)
            val checked=entry?.tracks?.contains(track)==true
            text.compoundDrawablePadding=8.dp
            val tick=if (!checked) null else getDrawable(R.drawable.panel_check)?.mutate()?.apply {
                setBounds(0,0,22.dp,22.dp)
                setTint(theme.accent)
            }
            text.setCompoundDrawablesRelative(null,null,tick,null)
            if (Build.VERSION.SDK_INT>=30)
                row.stateDescription=if (entry==null) null else if (checked) ui(R.string.p_selected) else ui(R.string.p_not_selected)
        }
        summary.visibility=if (entry==null) View.GONE else View.VISIBLE
        if (entry!=null && summary.tag!==entry) {
            summary.text=trackSummary(entry.tracks)
            summary.tag=entry
        }
        if (entry==null || picture.tag!==entry) {
            service?.cancelCover(picture)
            picture.tag=entry
            picture.scaleType=ImageView.ScaleType.CENTER
            val icon=if (entry==null) R.drawable.panel_plus_circle else R.drawable.panel_playlist
            picture.setImageDrawable(getDrawable(icon)?.mutate()?.apply { setTint(theme.text) })
            if (entry!=null) service?.collage(entry,picture) {
                if (picture.tag===entry && picture.isAttachedToWindow) {
                    picture.scaleType=ImageView.ScaleType.CENTER_CROP
                    picture.setImageBitmap(it)
                }
            }
        }
        return row
    }

    private fun openDrawer() {
        val theme=look ?: return
        if (drawer!=null) return
        if (query.hasFocus()) {
            query.clearFocus()
            getSystemService(android.view.inputmethod.InputMethodManager::class.java)
                .hideSoftInputFromWindow(query.windowToken,0)
        }
        val dialog=android.app.Dialog(this)
        drawer=dialog
        queue.isSelected=true
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        val shell=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setPadding(12.dp,12.dp,12.dp,12.dp)
            background=android.graphics.drawable.GradientDrawable().apply {
                setColor(theme.panel)
                setStroke(1.dp,theme.divider)
                cornerRadius=16.dp.toFloat()
            }
        }
        val tabs=SwitchStrip(this,pages=true)
        tabs.palette(theme)
        shell.addView(tabs,-1,40.dp)
        val box=TabPages(this)
        shell.addView(box,LinearLayout.LayoutParams(-1,0,1f))
        val title=TextView(this).apply {
            gravity=Gravity.CENTER_VERTICAL
            textSize=13f
            setPadding(4.dp,0,4.dp,0)
            setTextColor(theme.text)
        }
        title.setSingleLine()
        title.ellipsize=TextUtils.TruncateAt.END
        box.addView(title,-1,48.dp)
        val now=Tile(true,68).apply {
            number?.visibility=View.GONE
            length?.visibility=View.GONE
            setPadding(12.dp,12.dp,12.dp,12.dp)
            setOnClickListener {
                dialog.dismiss()
                show(showQueue=true)
                setView(true,false)
            }
        }
        val progress=ProgressLine(this,false).apply { palette(theme) }
        val current=FrameLayout(this).apply {
            addView(now,-1,-2)
            addView(progress,FrameLayout.LayoutParams(-1,18.dp,Gravity.BOTTOM).apply {
                setMargins(76.dp,0,12.dp,2.dp)
            })
        }
        box.addView(current)
        val rest=LinearLayout(this).apply {
            gravity=Gravity.CENTER_VERTICAL
            minimumHeight=48.dp
        }
        val remaining=TextView(this).apply {
            textSize=12f
            gravity=Gravity.END or Gravity.CENTER_VERTICAL
            setTextColor(theme.text)
            alpha=.65f
            setPadding(8.dp,0,4.dp,0)
        }
        val mix=GlyphButton(this,R.drawable.panel_shuffle).apply {
            contentDescription=ui(R.string.p_shuffle_upcoming_tracks)
            palette(theme)
            setOnClickListener { service?.send(Action.SHUFFLE_UPCOMING) }
        }
        rest.addView(TextView(this).apply {
            text=ui(R.string.p_up_next)
            setTextColor(theme.text)
            textSize=12f
            alpha=.6f
            setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
            setPadding(4.dp,0,0,0)
        })
        rest.addView(remaining,LinearLayout.LayoutParams(0,-2,1f))
        rest.addView(mix,40.dp,48.dp)
        box.addView(rest,-1,-2)
        var first=0
        val list=ListView(this).apply {
            divider=null
            isVerticalScrollBarEnabled=false
            setRecyclerListener { view ->
                val art=(view as? Tile)?.art ?: (view as? ViewGroup)?.getChildAt(0) as? ImageView
                art?.let { it.tag=null; service?.cancelCover(it) }
            }
        }
        fun visibleTracks()=if (drawerTab==0) order else playlists.firstOrNull()?.tracks
        box.addView(list,LinearLayout.LayoutParams(-1,0,1f))
        val data=object:BaseAdapter() {
            override fun getCount()=when(drawerTab) {
                0 -> order.size-first
                1 -> playlists.firstOrNull()?.tracks?.size ?: 0
                else -> maxOf(playlists.size,1)
            }
            override fun getItemId(position:Int)=position.toLong()
            override fun getItem(position:Int)=when(drawerTab) {
                0 -> order[first+position]
                1 -> playlists[0].tracks[position]
                else -> position
            }
            override fun getViewTypeCount()=2
            override fun getItemViewType(position:Int)=if (drawerTab==2) 1 else 0
            override fun getView(position:Int, old:View?,parent:ViewGroup):View {
                if (drawerTab==2) return playlistRow(position,old,theme)
                val tile=old as? Tile ?: Tile(true,56).apply {
                    number?.visibility=View.GONE
                    length?.visibility=View.GONE
                    val remove=GlyphButton(context,R.drawable.panel_close)
                    remove.palette(theme)
                    addView(remove,40.dp,40.dp)
                    setOnClickListener {
                        val index=list.getPositionForView(this)
                        if (index>=0) list.performItemClick(this,index,index.toLong())
                    }
                    setOnLongClickListener {
                        val index=list.getPositionForView(this)
                        if (index<0 || drawerTab==2) return@setOnLongClickListener false
                        startDragAndDrop(null,dragShadow(this),Drag(list,visibleTracks(),items,index),View.DRAG_FLAG_OPAQUE)
                    }
                }
                val id=getItem(position)
                bindTile(tile,id,position)
                val remove=tile.getChildAt(tile.childCount-1) as GlyphButton
                val favorite=drawerTab==1
                remove.symbol=if (favorite) R.drawable.panel_heart_full else R.drawable.panel_close
                remove.contentDescription=if (favorite) ui(R.string.p_remove_from_favorites) else ui(R.string.p_remove_from_queue)
                remove.isFocusable=false
                remove.setOnClickListener {
                    if (position in 0 until count && getItem(position)==id && favorite==(drawerTab==1)) {
                        if (favorite) service?.collection("remove",0,id)
                        else if (id!=selected) service?.send(Action.REMOVE,id.toLong())
                    }
                }
                return tile
            }
        }
        list.adapter=data
        val empty=TextView(this).apply {
            gravity=Gravity.CENTER
            setTextColor(theme.text)
            textSize=13f
        }
        box.addView(empty,LinearLayout.LayoutParams(-1,0,1f))
        list.emptyView=empty
        fun update() {
            val inQueue=drawerTab==0 && selected in items.indices
            first=if (inQueue) order.indexOf(selected)+1 else 0
            val count=data.count
            empty.text=when (drawerTab) {
                1 -> ui(R.string.p_favorites_hint)
                0 -> if (!inQueue) ui(R.string.p_the_queue_is_empty) else ""
                else -> ""
            }
            empty.alpha=.7f
            current.visibility=if (inQueue) View.VISIBLE else View.GONE
            rest.visibility=current.visibility
            title.visibility=if (count==0 && !inQueue) View.GONE else View.VISIBLE
            title.alpha=if (inQueue) .65f else 1f
            title.textSize=if (inQueue) 12f else 13f
            title.setTypeface(android.graphics.Typeface.DEFAULT,if (inQueue) 1 else 0)
            drawerProgress=if (inQueue) progress else null
            if (inQueue) {
                val state=service?.state
                val origin=when(val index=state?.source ?: -1) {
                    -2 -> ui(R.string.p_source_library)
                    -1 -> ui(R.string.p_source_queue)
                    0 -> ui(R.string.p_source_favorites)
                    else -> playlists.getOrNull(index)?.name?.let { ui(R.string.p_source_playlist, it) } ?: ui(R.string.p_source_queue)
                }
                title.text=ui(R.string.p_playing_from, origin).uppercase()
                bindTile(now,selected,0)
                progress.max=(state?.duration?.toInt() ?: 1).coerceAtLeast(1)
                progress.progress=state?.position?.toInt() ?: 0
                remaining.text=trackSummary(order,first)
                mix.visibility=if (count>1) View.VISIBLE else View.GONE
            } else title.text=if (drawerTab==1) ui(R.string.p_open_favorites, count)
                else ui(R.string.p_save_queue_as_playlist)
            data.notifyDataSetChanged()
        }
        title.setOnClickListener {
            dialog.dismiss()
            when (drawerTab) {
                0 -> { show(showQueue=true); setView(true,false) }
                1 -> if (playlists.isNotEmpty()) { show(list=0); setView(true,false) }
                else -> promptList("save")
            }
        }
        list.setOnItemClickListener { _,_,index,_ ->
            if (index !in 0 until data.count) return@setOnItemClickListener
            dialog.dismiss()
            when(drawerTab) {
                0 -> service?.send(Action.PLAY_QUEUED,(first+index).toLong())
                1 -> service?.send(Action.PLAY_LIST,index.toLong(),list=0)
                else -> if (index==0) promptList("new") else { show(list=index); setView(true,false) }
            }
        }
        list.acceptTracks(::visibleTracks) { from,to ->
            if (drawerTab==2) return@acceptTracks false
            if (from==to) {
                dialog.dismiss()
                trackMenu(data.getItem(from))
            } else if (drawerTab==0) service?.send(Action.MOVE,(first+from).toLong(),first+to)
            else service?.send(Action.MOVE_IN_LIST,from.toLong(),to,0)
            true
        }
        val positions=IntArray(3)
        val offsets=IntArray(3)
        fun tab(index:Int) {
            positions[drawerTab]=list.firstVisiblePosition
            offsets[drawerTab]=list.getChildAt(0)?.top ?: 0
            if (theme.motion && index!=drawerTab) box.slideFrom(if (index>drawerTab) 1 else -1)
            drawerTab=index
            tabs.select(index)
            update()
            list.setSelectionFromTop(positions[index],offsets[index])
            for (i in 0 until tabs.childCount) {
                val tab=tabs.getChildAt(i) as TextView
                tab.alpha=if (i==index) 1f else .68f
                tab.setTypeface(android.graphics.Typeface.DEFAULT,if (i==index) 1 else 0)
            }
        }
        box.swipe={ direction ->
            val to=drawerTab+direction
            if (to in 0..2) tab(to) else if (to<0) dialog.dismiss()
        }
        listOf(ui(R.string.p_queue),ui(R.string.favorite_name),ui(R.string.p_playlists)).forEachIndexed { i,name ->
            tabs.addView(TextView(this).apply {
                text=name
                textSize=12f
                maxLines=1
                ellipsize=TextUtils.TruncateAt.END
                setAutoSizeTextTypeUniformWithConfiguration(11.dp,textSize.toInt().coerceAtLeast(11.dp+1),1,
                    android.util.TypedValue.COMPLEX_UNIT_PX)
                setTextColor(theme.text)
                gravity=Gravity.CENTER
                isFocusable=true
                setOnClickListener { tab(i) }
            },LinearLayout.LayoutParams(0,-1,1f))
        }
        tab(drawerTab)
        refreshDrawer={ update() }
        // Высота основного окна ещё может быть уменьшена клавиатурой поиска.
        val inset=FrameLayout(this).apply {
            setPadding(0,8.dp,0,8.dp)
            addView(shell,-1,-1)
        }
        dialog.setContentView(inset)
        dialog.setCanceledOnTouchOutside(true)
        dialog.setOnDismissListener {
            service?.cancelCover(now.art)
            list.adapter=null
            if (drawer===dialog) {
                queue.isSelected=false
                refreshDrawer=null
                drawerProgress=null
                drawer=null
            }
        }
        dialog.window?.apply {
            setBackgroundDrawable(android.graphics.drawable.ColorDrawable(Color.TRANSPARENT))
            setDimAmount(.1f)
            setGravity(Gravity.END or Gravity.CENTER_VERTICAL)
            attributes=attributes.apply { x=8.dp }
            setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_STATE_ALWAYS_HIDDEN or
                WindowManager.LayoutParams.SOFT_INPUT_ADJUST_NOTHING)
            val gap=if (screen.width<360.dp || resources.configuration.fontScale>1.1f) 16.dp else 48.dp
            setLayout(minOf(388.dp,screen.width-gap),ViewGroup.LayoutParams.MATCH_PARENT)
        }
        dialog.window?.setWindowAnimations(if (theme.motion) R.style.BlikSide else 0)
        dialog.show()
    }

    private fun listMenu() {
        val player = service ?: return
        val availableLists=player.playlists
        val labels=mutableListOf(ui(R.string.p_library_count, available),ui(R.string.p_queue_count, order.size))
        availableLists.mapIndexedTo(labels) { index, entry ->
            val title=if (index==0) ui(R.string.favorite_name) else entry.name
            "$title · ${entry.tracks.size}"
        }
        val selected=if (showingQueue) 1 else if (listIndex<0) 0 else listIndex+2
        labels.add(ui(R.string.p_import_m3u_m3u8))
        look?.menu(source,labels,selected) { index ->
            when (index) {
                selected -> Unit
                0 -> show()
                1 -> show(showQueue=true)
                labels.lastIndex -> selectCollection(true, "")
                else -> {
                    val name=availableLists[index-2].name
                    val at=player.playlists.indexOfFirst { it.name==name }
                    if (at>=0) show(list=at)
                }
            }
        }
    }

    private fun collectionOptions(player: Playback, option: (String, String, Int, () -> Unit) -> Unit) {
        if (player.shared) option(ui(R.string.p_backups), ui(R.string.p_backup_keywords), R.drawable.panel_box) {
            player.copySettings { flags ->
                if (service === player && !isFinishing && !isDestroyed) {
                    val checked = booleanArrayOf(flags and 1 != 0, flags and 2 != 0)
                    panelDialog(this,look).setTitle(ui(R.string.p_collection_and_playlist_backups))
                        .setMultiChoiceItems(arrayOf(ui(R.string.p_in_documents), ui(R.string.p_in_the_android_system_backup)), checked) { _, i, on ->
                            checked[i] = on
                        }
                        .setPositiveButton(ui(R.string.p_save)) { _, _ ->
                            player.setCopies((if (checked[0]) 1 else 0) + (if (checked[1]) 2 else 0))
                        }
                        .setNegativeButton(ui(R.string.p_cancel), null).show()
                }
            }
        }
        option(ui(R.string.p_import_m3u_m3u8), ui(R.string.p_playlists_m3u_m3u8), R.drawable.panel_download) { selectCollection(true, "") }
        option(ui(R.string.p_import_collection), ui(R.string.p_collection_keywords), R.drawable.panel_download) { selectCollection(true) }
        option(ui(R.string.p_export_collection), ui(R.string.p_collection_keywords), R.drawable.panel_arrow_up) { selectCollection(false) }
        option(ui(R.string.p_seasonal_reminders), ui(R.string.p_notifications_holidays), R.drawable.panel_bell) {
            val allowed = SeasonNote.allowed(this)
            val active = player.reminders && allowed
            val dialog = panelDialog(this,look).setTitle(ui(R.string.p_seasonal_reminders_label))
                .setMessage(ui(R.string.p_reminder_hint))
                .setNegativeButton(ui(R.string.p_cancel), null)
            if (player.reminders) dialog.setNeutralButton(ui(R.string.p_disable)) { _, _ -> player.setReminders(false) }
            if (!active) dialog.setPositiveButton(if (player.reminders) ui(R.string.p_allow_notifications) else ui(R.string.p_enable)) { _, _ ->
                if (!player.reminders) player.setReminders(true)
                if (Build.VERSION.SDK_INT >= 33 && !granted(permission.POST_NOTIFICATIONS)) {
                    requestPermissions(arrayOf(permission.POST_NOTIFICATIONS), 7)
                } else if (!allowed) notificationSettings()
            }
            dialog.show()
        }
    }

    private fun currentMenu(): Boolean {
        if (selected !in 0 until available) return false
        trackMenu(selected)
        return true
    }

    private fun choosePlaylists(index:Int,track:Track) {
        val theme=look ?: return
        val player=service ?: return
        if (items.getOrNull(index)!==track) return
        val data=object:BaseAdapter() {
            override fun getCount()=maxOf(1,playlists.size)
            override fun getItemId(position:Int)=position.toLong()
            override fun getItem(position:Int)=if (position==0) null else playlists[position]
            override fun getView(position:Int,old:View?,parent:ViewGroup):View =
                playlistRow(position,old,theme,index)
        }
        val title=trackHeader(index,track,theme,true)
        val dialog=trackSheet(title,data,theme)
        dialog.listView.setOnItemClickListener { _,row,at,_ ->
            if (service!==player || items.getOrNull(index)!==track) {
                dialog.dismiss()
                Toast.makeText(this,ui(R.string.p_library_changed),Toast.LENGTH_SHORT).show()
            } else if (at==0) {
                promptList("new_with_track",index) {
                    if (dialog.isShowing) data.notifyDataSetChanged()
                }
            } else {
                val target=playlists.getOrNull(at)
                if (target!=null && target===row.tag) {
                    player.collection(if (index in target.tracks) "remove" else "add",at,index) {
                        if (dialog.isShowing) data.notifyDataSetChanged()
                    }
                } else data.notifyDataSetChanged()
            }
        }
    }

    private fun trackHeader(index:Int,track:Track,theme:Look,picker:Boolean):LinearLayout {
        val title=LinearLayout(this).apply {
            gravity=Gravity.CENTER_VERTICAL
            setPadding(16.dp,12.dp,16.dp,12.dp)
        }
        val picture=ImageView(this).apply {
            clipToOutline=true
            background=android.graphics.drawable.GradientDrawable().apply {
                cornerRadius=8.dp.toFloat()
                setColor(0x22808080)
            }
        }
        val size=48.dp
        title.addView(picture,size,size)
        val image=service?.cover(track,picture) { picture.setImageBitmap(it) }
        if (image==null) picture.setImageDrawable(NoCover(track.title,theme.dark)) else picture.setImageBitmap(image)
        val lines=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setPadding(12.dp,0,0,0)
        }
        title.addView(lines,LinearLayout.LayoutParams(0,-2,1f))
        fun line(value:String,sp:Float,bold:Boolean)=TextView(this).apply {
            setSingleLine()
            ellipsize=TextUtils.TruncateAt.END
            text=value
            if (bold) setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
            setTextColor(if (bold) theme.text else theme.secondary)
            textSize=sp
            lines.addView(this)
        }
        if (picker) {
            line(ui(R.string.p_add_to_playlist),12f,false)
            line(track.title,14f,true)
        } else {
            line(track.title,16f,true)
            fun details(album:String)=when {
                album.isBlank() -> track.artist
                track.artist.isBlank() -> album
                else -> track.artist+" · "+album
            }
            val under=line(details(if (selected==index) service?.currentAlbum.orEmpty() else ""),12f,false)
            if (selected!=index) service?.album(index,track) { under.text=details(it) }
        }
        return title
    }

    private fun trackMenu(index: Int) {
        val actions = linkedMapOf<String, () -> Unit>()
        val track = items.getOrNull(index) ?: return
        val commands = linkedMapOf<String, () -> Unit>()
        fun item(caption: String, action: Action) {
            commands[caption] = {
                if (items.getOrNull(index) === track) service?.send(action, index.toLong())
            }
        }
        actions[ui(R.string.p_edit_track)] = {
            service?.edit(track) { snapshot ->
                if (!isFinishing && !isDestroyed) editTrack(track, snapshot)
            }
        }
        fun membership(list: Int, add: Boolean) {
            if (items.getOrNull(index) === track) service?.collection(if (add) "add" else "remove", list, index)
        }
        if (index < available && playlists.isNotEmpty()) {
            val favorite = index in playlists[0].tracks
            actions[if (favorite) ui(R.string.p_remove_from_favorites) else ui(R.string.p_add_to_favorites)] = { membership(0, !favorite) }
            if (listIndex > 0 && playlists.getOrNull(listIndex)?.tracks?.contains(index)==true) {
                val list = listIndex
                actions[ui(R.string.p_remove_from_playlist)] = { membership(list, false) }
            }
            actions[ui(R.string.p_add_to_playlist_label)] = { choosePlaylists(index,track) }
        }
        if (index==selected) actions[ui(R.string.p_show_queue)] = { drawerTab=0; openDrawer() }
        else {
            actions[ui(R.string.p_queue)] = {}
            item(ui(R.string.p_play_next), Action.PLAY_NEXT)
            item(ui(R.string.p_add_to_end_of_queue), Action.ADD_TO_END)
            if (index in order) item(ui(R.string.p_remove_from_queue), Action.REMOVE)
        }
        if (service?.showShops == true) {
            actions[ui(R.string.p_support_the_artist)] = {
                service?.let { player ->
                    catalog = Catalog(this, player,look).also { it.search(track.artist, track.title) }
                }
            }
        }
        if (service?.shared == true) {
            actions[ui(R.string.p_delete_file)] = {
                service?.let { player ->
                    player.edit(track, fileOnly = true) { snapshot ->
                        if (!isFinishing && !isDestroyed) removeFile(player, JSONObject(snapshot))
                    }
                }
            }
        }
        val labels = actions.keys.toTypedArray()
        val theme=look ?: return
        val title=trackHeader(index,track,theme,false)
        val favorite=labels.firstOrNull { it==ui(R.string.p_remove_from_favorites) || it==ui(R.string.p_add_to_favorites) }
        var queueOpen=false
        val options=labels.filter { it!=favorite }.toMutableList()
        val choices=object:ArrayAdapter<String>(this,android.R.layout.simple_list_item_1,options) {
            override fun getView(position:Int,recycled:View?,parent:ViewGroup):View {
                val row=super.getView(position,recycled,parent) as TextView
                val symbol=when (options[position]) {
                    ui(R.string.p_edit_track) -> R.drawable.panel_edit
                    ui(R.string.p_add_to_playlist_label) -> R.drawable.panel_playlist_add
                    ui(R.string.p_queue),ui(R.string.p_show_queue) -> R.drawable.panel_playlist
                    ui(R.string.p_play_next) -> R.drawable.panel_play_next
                    ui(R.string.p_add_to_end_of_queue) -> R.drawable.panel_play_last
                    ui(R.string.p_support_the_artist) -> R.drawable.panel_store
                    ui(R.string.p_delete_file) -> R.drawable.panel_trash
                    else -> R.drawable.panel_minus_circle
                }
                val color=if (symbol==R.drawable.panel_trash) theme.danger else theme.text
                val icon=getDrawable(symbol)?.mutate()?.apply {
                    setBounds(0,0,18.dp,18.dp)
                    setTint(if (symbol==R.drawable.panel_trash) theme.danger else theme.secondary)
                }
                row.setTextColor(color)
                val toggle=options[position]==ui(R.string.p_queue)
                val arrow=if (!toggle) null else android.graphics.drawable.RotateDrawable().apply {
                    drawable=getDrawable(R.drawable.panel_chevron)?.mutate()?.apply { setTint(color); alpha=170 }
                    fromDegrees=if (queueOpen) 270f else 90f
                    toDegrees=fromDegrees
                    level=10000
                    setBounds(0,0,16.dp,16.dp)
                }
                if (android.os.Build.VERSION.SDK_INT>=30)
                    row.stateDescription=if (!toggle) null else if (queueOpen) ui(R.string.p_expanded) else ui(R.string.p_collapsed)
                row.setCompoundDrawables(icon?.let(theme::feedback),null,arrow,null)
                row.compoundDrawablePadding=12.dp
                row.textSize=14f
                val before=if (symbol==R.drawable.panel_trash) 12.dp else 0
                val after=if (symbol==R.drawable.panel_edit) 12.dp else 0
                row.importantForAccessibility=View.IMPORTANT_FOR_ACCESSIBILITY_YES
                row.minHeight=48.dp+before+after
                row.gravity=Gravity.START or Gravity.CENTER_VERTICAL
                row.setPadding(if (options[position] in commands) 32.dp else 16.dp,before+6.dp,16.dp,after+6.dp)
                if (before+after>0) {
                    val line=android.graphics.drawable.GradientDrawable().apply {
                        setColor(theme.divider)
                        setSize(-1,1.dp)
                    }
                    row.foreground=android.graphics.drawable.LayerDrawable(arrayOf(line)).apply {
                        setLayerGravity(0,Gravity.FILL_HORIZONTAL or if (before>0) Gravity.TOP else Gravity.BOTTOM)
                        setLayerInset(0,16.dp,6.dp,16.dp,6.dp)
                    }
                } else row.foreground=null
                if (options[position]==ui(R.string.p_edit_track)) row.text=ui(R.string.p_edit_track_action)
                if (options[position]==ui(R.string.p_add_to_playlist_label)) row.text=ui(R.string.p_add_to_playlist_action)
                return row
            }
        }
        val sheet=trackSheet(title,choices,theme)
        if (favorite!=null) {
            val icon=if (favorite==ui(R.string.p_add_to_favorites)) R.drawable.panel_heart else R.drawable.panel_heart_full
            glyph(title,icon,favorite) {
                sheet.dismiss()
                actions[favorite]?.invoke()
            }.palette(theme)
        }
        sheet.listView.setOnItemClickListener { _,_,i,_ ->
            val key=options[i]
            if (key==ui(R.string.p_queue)) {
                queueOpen=!queueOpen
                if (queueOpen) options.addAll(i+1,commands.keys) else options.removeAll(commands.keys)
                choices.notifyDataSetChanged()
            } else {
                sheet.dismiss()
                (actions[key] ?: commands[key])?.invoke()
            }
        }
    }

    private fun trackSheet(title:LinearLayout,choices:ListAdapter,theme:Look):AlertDialog {
        val header=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            val handle=View(context).apply {
                background=android.graphics.drawable.GradientDrawable().apply {
                    cornerRadius=2.dp.toFloat()
                    setColor(theme.text and 0xffffff or 0x7f000000)
                }
            }
            addView(handle,LinearLayout.LayoutParams(36.dp,4.dp).apply {
                gravity=Gravity.CENTER_HORIZONTAL
                topMargin=12.dp
            })
            addView(title)
            addView(View(context).apply { setBackgroundColor(theme.divider) },
                LinearLayout.LayoutParams(-1,1.dp).apply {setMargins(16.dp,0,16.dp,0)})
        }
        val sheet=AlertDialog.Builder(this).setCustomTitle(header).setAdapter(choices,null).create()
        sheet.setOnDismissListener { service?.cancelCover(title.getChildAt(0)) }
        sheet.window?.apply {
            setGravity(Gravity.BOTTOM)
            setWindowAnimations(if (theme.motion) R.style.BlikSheet else 0)
            setDimAmount(.28f)
            setBackgroundDrawable(android.graphics.drawable.GradientDrawable().apply {
                cornerRadius=16.dp.toFloat()
                setColor(theme.panel)
            })
        }
        sheet.show()
        sheet.window?.apply {
            attributes=attributes.apply { y=8.dp }
            setLayout(minOf(460.dp,screen.width-16.dp),-2)
        }
        sheet.listView.divider=null
        var start = 0f
        header.setOnTouchListener { view,event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> start=event.rawY
                MotionEvent.ACTION_MOVE -> sheet.window?.decorView?.translationY=(event.rawY-start).coerceAtLeast(0f)
                MotionEvent.ACTION_UP,MotionEvent.ACTION_CANCEL -> {
                    if (event.actionMasked==MotionEvent.ACTION_UP && event.rawY-start>60.dp) sheet.dismiss()
                    else {
                        sheet.window?.decorView?.animate()?.translationY(0f)?.setDuration(if (theme.motion) 130 else 0)?.start()
                        view.performClick()
                    }
                }
            }
            true
        }
        sheet.listView.setOnTouchListener { list, event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> start = if (list.canScrollVertically(-1)) Float.NaN else event.rawY
                MotionEvent.ACTION_UP -> if (event.rawY - start > 60.dp) {
                    sheet.dismiss()
                    return@setOnTouchListener true
                }
            }
            false
        }
        return sheet
    }

    private var picked: ((android.net.Uri) -> Unit)? = null

    private var answer: ((Boolean) -> Unit)? = null

    private fun removeFile(player: Playback, row: JSONObject) {
        val path = row.getString("path")
        fun remove(operation: MediaAction) {
            fun applyRemoval() {
                player.saveFiles({
                    if (!player.usesMediaStore) {
                        val file = java.io.File(path)
                        Native.mediaTarget(path, row.getJSONObject("stamp").toString(), file.nameWithoutExtension)
                        check(file.delete()) { ui(R.string.p_couldnt_delete_the_file) }
                    }
                    JSONObject().put("removed", path).put("moved", JSONObject())
                        .put("errors", JSONArray()).toString()
                }) { _, problem ->
                    if (problem != null) Toast.makeText(this, problem, Toast.LENGTH_LONG).show()
                }
            }
            if (!player.usesMediaStore) {
                if (operation == MediaAction.DELETE) applyRemoval()
            } else authorize(player, listOf(row), operation) { error ->
                if (error == null) applyRemoval()
                else Toast.makeText(this, error, Toast.LENGTH_SHORT).show()
            }
        }
        val permanent = !player.usesMediaStore || player.eraseNow
        panelDialog(this,look).setTitle(if (permanent) ui(R.string.p_delete_this_file_permanently) else ui(R.string.p_move_this_file_to_the_trash))
            .setMessage(java.io.File(path).name)
            .setPositiveButton(if (permanent) ui(R.string.p_delete_permanently) else ui(R.string.p_move_to_trash)) { _, _ ->
                if (service === player) remove(if (permanent) MediaAction.DELETE else MediaAction.TRASH)
            }.setNegativeButton(ui(R.string.p_cancel), null).show()
    }

    private fun authorize(player: Playback, rows: List<JSONObject>, operation: MediaAction = MediaAction.WRITE,
                          done: (String?) -> Unit) {
        if (answer != null) return done(ui(R.string.p_wait_for_the_system_to_respond))
        answer = { granted -> done(if (granted) null else ui(R.string.p_changes_canceled)) }
        player.request(rows, operation) { ask, problem ->
            if (isDestroyed || isFinishing) return@request
            try {
                if (ask != null) {
                    startIntentSenderForResult(ask.intentSender, 2, null, 0, 0, 0)
                } else {
                    answer = null
                    done(problem)
                }
            } catch (e: Exception) {
                answer = null
                done(e.reason())
            }
        }
    }

    private var collection: Pair<android.net.Uri, Boolean>? = null
    private var playlistFile: String? = null
    private var coverList: String? = null
    private var coverUri: android.net.Uri? = null
    private var readingCover = false
    private var journalUri: android.net.Uri? = null
    private var openAudio: android.net.Uri? = null
    private var refreshMusic = false

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.action == Intent.ACTION_VIEW) {
            openAudio = intent.data
            transferIfReady()
        }
    }

    private fun selectCollection(importing: Boolean, playlist: String? = null): Boolean {
        playlistFile = playlist
        val intent = Intent(if (importing) Intent.ACTION_OPEN_DOCUMENT else Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
        // Иначе DocumentsUI при совпадении имён ставит номер после расширения.
        intent.type = when {
            importing -> "*/*"
            playlist != null -> android.webkit.MimeTypeMap.getSingleton().getMimeTypeFromExtension("m3u8")
                ?: "audio/x-mpegurl"
            else -> "application/octet-stream"
        }
        if (!importing) intent.putExtra(Intent.EXTRA_TITLE,
            playlist?.let { (if (listIndex==0) ui(R.string.favorite_name) else it).replace('/', '_').replace(92.toChar(), '_') + ".m3u8" } ?: ui(R.string.file_collection))
        try {
            startActivityForResult(intent, when {
                playlist != null -> if (importing) 8 else 9
                else -> if (importing) 4 else 5
            })
        } catch (e: ActivityNotFoundException) {
            Toast.makeText(this, ui(R.string.p_no_file_picker_installed), Toast.LENGTH_LONG).show()
        }
        return true
    }

    private fun selectAudio() {
        // Android может отдать .zvell как application/octet-stream.
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).setType("*/*")
            .addCategory(Intent.CATEGORY_OPENABLE)
        try {
            startActivityForResult(intent, 7)
        } catch (e: ActivityNotFoundException) {
            Toast.makeText(this, ui(R.string.p_no_file_picker_installed), Toast.LENGTH_LONG).show()
        }
    }

    private fun transferIfReady() {
        val player = service ?: return
        if (player.state == null && player.error == null) return
        if (refreshMusic) {
            refreshMusic = false
            player.refreshLibrary(false)
        }
        applyPicture()
        openAudio?.let { uri ->
            openAudio = null
            player.openAudio(uri)
        }
        collection?.let { (uri, importing) ->
            collection = null
            val target = playlistFile
            playlistFile = null
            if (player.state != null) player.transfer(uri, importing, target)
            else Toast.makeText(this, player.error, Toast.LENGTH_LONG).show()
        }
        journalUri?.let { uri ->
            journalUri = null
            player.shareJournal(uri) {
                if (!isFinishing && !isDestroyed) {
                    val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_STREAM, uri)
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    try { startActivity(Intent.createChooser(send, ui(R.string.p_share_log))) }
                    catch (_: ActivityNotFoundException) {
                        Toast.makeText(this, ui(R.string.p_log_share_unavailable), Toast.LENGTH_LONG).show()
                    }
                }
            }
        }
    }

    @Deprecated("Системный выбор обложки и подтверждение записи")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if ((requestCode in 4..6 || requestCode in 8..9) && resultCode == RESULT_OK) {
            val uri = data?.data ?: return
            if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
                Toast.makeText(this, ui(R.string.p_file_unavailable), Toast.LENGTH_LONG).show()
                return
            }
            if (requestCode == 6) journalUri = uri else {
                if (requestCode in 8..9 && playlistFile == null) {
                    Toast.makeText(this, ui(R.string.p_select_the_playlist_again), Toast.LENGTH_LONG).show()
                    return
                }
                collection = uri to (requestCode == 4 || requestCode == 8)
            }
            transferIfReady()
        }
        if (requestCode == 10 && resultCode == RESULT_OK) data?.data?.let {
            try {
                MusicTree.grant(contentResolver, it)
                refreshMusic = true
                transferIfReady()
            } catch (e: Exception) {
                Toast.makeText(this, ui(R.string.p_music_error, e.reason()), Toast.LENGTH_LONG).show()
            }
        }
        if (requestCode == 2) {
            val callback = answer
            answer = null
            callback?.invoke(resultCode == RESULT_OK)
        }
        if (requestCode == 1) {
            coverUri = if (resultCode == RESULT_OK) data?.data else null
            if (coverUri == null) coverList = null else applyPicture()
        }
        if (requestCode == 7 && resultCode == RESULT_OK) data?.data?.let {
            openAudio = it
            transferIfReady()
        }
    }

    private fun choosePicture(playlist: String? = null, error: (String) -> Unit) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).setType("image/*")
            .addCategory(Intent.CATEGORY_OPENABLE)
            .putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/jpeg", "image/png", "image/webp"))
        try {
            startActivityForResult(intent, 1)
            coverList = playlist
            coverUri = null
        }
        catch (_: ActivityNotFoundException) { error(ui(R.string.p_no_image_picker_installed)) }
    }

    private fun readPicture(uri: android.net.Uri): ByteArray {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT) { ui(R.string.p_file_unavailable) }
        val fd = contentResolver.openFileDescriptor(uri, "r") ?: error(ui(R.string.p_cant_access_the_cover))
        return fd.use { Native.prepareCover(it.fd) }
    }

    private fun applyPicture() {
        val uri = coverUri ?: return
        val name = coverList
        if (name == null) {
            if (pendingDraft != null) return
            coverUri = null
            picked?.invoke(uri) ?: Toast.makeText(this, ui(R.string.p_cant_access_the_cover), Toast.LENGTH_LONG).show()
            return
        }
        if (readingCover || service?.state == null && service?.error == null) return
        readingCover = true
        java.util.concurrent.ForkJoinPool.commonPool().execute {
            val result = try { Result.success(readPicture(uri)) } catch (e: Exception) { Result.failure(e) }
            runOnUiThread {
                readingCover = false
                if (isDestroyed || isFinishing) return@runOnUiThread
                if (uri !== coverUri) return@runOnUiThread applyPicture()
                // Пока открыт системный выбор файла, Android может пересоздать службу и списки.
                val player = service ?: return@runOnUiThread
                if (player.state == null && player.error == null) return@runOnUiThread
                coverUri = null
                coverList = null
                val index = player.playlists.indexOfFirst { it.name == name }
                val jpeg = result.getOrNull()
                if (player.state != null && index > 0 && jpeg != null) player.collection("cover", index, jpeg = jpeg)
                else Toast.makeText(this, result.exceptionOrNull()?.message ?: ui(R.string.p_select_the_playlist_again),
                    Toast.LENGTH_LONG).show()
            }
        }
    }

    // Снимок хранит исходную метку файла для проверки перед записью. JPEG может не поместиться в Bundle.
    private class EditorDraft(val track: Track, val snapshot: String, val values: List<String>,
                              val stem: String, val jpeg: ByteArray?, val filePage: Boolean, val offset: Int)
    private var editor: android.app.Dialog? = null
    private var captureDraft: (() -> EditorDraft?)? = null
    private var pendingDraft: EditorDraft? = null

    @Suppress("DEPRECATION", "OVERRIDE_DEPRECATION")
    override fun onRetainNonConfigurationInstance(): Any? = captureDraft?.invoke() ?: pendingDraft

    private fun editTrack(track: Track, snapshot: String, draft: EditorDraft? = null) {
        val tags = JSONObject(snapshot)
        val original = tags.getJSONArray("fields")
        val embedded = tags.getBoolean("embedded")
        val theme=look ?: return
        val dialog=android.app.Dialog(this)
        editor=dialog
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        val root=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setBackgroundColor(theme.panel)
            setPadding(12.dp,6.dp,12.dp,8.dp)
        }
        val top=LinearLayout(this).apply {
            gravity=Gravity.CENTER_VERTICAL
            minimumHeight=56.dp
            setPadding(0,0,0,8.dp)
        }
        val close=glyph(top,R.drawable.panel_close,ui(R.string.p_close)) { dialog.dismiss() }
        val captions=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL }
        captions.addView(TextView(this).apply {
            text=track.title
            textSize=16f
            setSingleLine()
            ellipsize=TextUtils.TruncateAt.END
            setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
        })
        captions.addView(TextView(this).apply { text=ui(R.string.p_edit_track); textSize=12f; alpha=.7f })
        top.addView(captions,LinearLayout.LayoutParams(0,-2,1f).apply { marginEnd=8.dp })
        val save=Button(this).apply {
            text=ui(R.string.p_save)
            isAllCaps=false
            textSize=13f
        }
        top.addView(save)
        root.addView(top,-1,-2)
        val switch=SwitchStrip(this)
        root.addView(switch,-1,40.dp)
        val scroll=ScrollView(this)
        val body=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL }
        val pages=listOf(ui(R.string.p_tags),ui(R.string.p_file)).mapIndexed { i,name ->
            val part=LinearLayout(this).apply {
                orientation=LinearLayout.VERTICAL
                setPadding(4.dp,16.dp,4.dp,12.dp)
                visibility=if (i==0) View.VISIBLE else View.GONE
            }
            body.addView(part)
            switch.addView(TextView(this).apply {
                text=name
                textSize=14f
                gravity=Gravity.CENTER
                isFocusable=true
                setOnClickListener {
                    switch.select(i)
                    for (n in 0..1) body.getChildAt(n).visibility=if (n==i) View.VISIBLE else View.GONE
                    scroll.scrollTo(0,0)
                    if (theme.motion) {
                        part.alpha=.3f
                        part.animate().alpha(1f).setDuration(180).start()
                    }
                }
            },LinearLayout.LayoutParams(0,-1,1f))
            part
        }
        switch.select(0)
        val panel=pages[0]
        val art=LinearLayout(this).apply { gravity=Gravity.TOP }
        val picture=ImageView(this).apply {
            scaleType=ImageView.ScaleType.CENTER_CROP
            clipToOutline=true
            background=android.graphics.drawable.GradientDrawable().apply {
                cornerRadius=8.dp.toFloat()
                setColor(0x22808080)
            }
        }
        val artSide=if (resources.configuration.screenWidthDp<360) 80.dp else 96.dp
        art.addView(picture,artSide,artSide)
        val buttons=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setPadding(12.dp,0,0,0)
        }
        art.addView(buttons,LinearLayout.LayoutParams(0,-2,1f))
        panel.addView(art)
        fun input(parent:LinearLayout,caption:String,short:Boolean=false,suffix:String=""):EditText {
            val frame=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL }
            parent.addView(frame,LinearLayout.LayoutParams(if (short) 140.dp else -1,-2).apply {
                topMargin=if (parent.childCount==0) 0 else 12.dp
            })
            frame.addView(TextView(this).apply {
                text=caption
                textSize=12f
                setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
                setPadding(0,0,0,4.dp)
                importantForAccessibility=View.IMPORTANT_FOR_ACCESSIBILITY_NO
            })
            val box=FrameLayout(this)
            frame.addView(box,-1,-2)
            val field=EditText(this).apply {
                theme.inputField(this)
                minHeight=48.dp
                gravity=Gravity.CENTER_VERTICAL
                contentDescription=caption
                setSingleLine()
            }
            box.addView(field,-1,-2)
            if (suffix.isNotEmpty()) {
                val ext=TextView(this).apply {
                    text=suffix
                    textSize=14f
                    alpha=.7f
                    gravity=Gravity.CENTER_VERTICAL
                    setPadding(8.dp,0,12.dp,0)
                }
                box.addView(ext,FrameLayout.LayoutParams(-2,-1,Gravity.END))
                field.setPadding(12.dp,0,20.dp+ext.paint.measureText(suffix).toInt(),0)
            }
            return field
        }
        val fields = listOf(ui(R.string.p_title), ui(R.string.p_artist_label), ui(R.string.p_album), ui(R.string.p_year), ui(R.string.p_genre)).mapIndexed { i, caption ->
            input(panel,caption,i==3).apply {
                if (i==3) inputType=android.text.InputType.TYPE_CLASS_NUMBER
                setText(draft?.values?.get(i) ?: original.getString(i))
            }
        }
        val file=java.io.File(tags.getString("path"))
        val row=pages[1]
        val suffix=if (file.extension.isEmpty()) "" else "."+file.extension
        val stem=input(row,ui(R.string.p_file_name),suffix=suffix).apply { setText(draft?.stem ?: file.nameWithoutExtension) }
        val suggest = Button(this).apply {
            isAllCaps = false
            text = ui(R.string.p_from_tags)
            setOnClickListener {
                stem.setText(Native.nameByTags(fields[1].text.toString(), fields[0].text.toString()))
            }
            row.addView(this,LinearLayout.LayoutParams(-2,-2).apply { gravity=Gravity.END })
        }
        fun fact(name:String,value:String) {
            val line=LinearLayout(this).apply {
                orientation=LinearLayout.VERTICAL
                setPadding(0,8.dp,0,8.dp)
            }
            line.addView(TextView(this).apply { text=name; textSize=12f; alpha=.74f })
            line.addView(TextView(this).apply {
                text=value
                textSize=14f
                setTextIsSelectable(true)
            })
            row.addView(line)
        }
        file.parent?.let { fact(ui(R.string.p_folder),it.trimEnd('/')+"/") }
        fact(ui(R.string.p_format),file.extension.uppercase())
        fact(ui(R.string.p_size),tags.getString("size_label"))
        if (track.seconds>0) fact(ui(R.string.p_duration),clock(track.seconds))
        val problem = TextView(this).also {
            it.accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE
            it.visibility=View.GONE
            it.afterChange { text -> it.visibility=if (text.isEmpty()) View.GONE else View.VISIBLE }
            root.addView(it)
        }
        scroll.addView(body)
        root.addView(scroll,LinearLayout.LayoutParams(-1,0,1f))
        dialog.setContentView(root)
        dialog.window?.apply {
            setBackgroundDrawable(android.graphics.drawable.ColorDrawable(theme.panel))
            setWindowAnimations(if (theme.motion) R.style.BlikSheet else 0)
            setSoftInputMode(WindowManager.LayoutParams.SOFT_INPUT_ADJUST_RESIZE)
            setLayout(-1,-1)
        }
        dialog.show()
        var jpeg: ByteArray? = null
        button(buttons, ui(R.string.p_choose_cover)) {
            choosePicture { problem.text = it }
        }.contentDescription = ui(R.string.p_choose_cover_label)
        fun display(bytes: ByteArray?) {
            jpeg = bytes
            buttons.getChildAt(1).visibility=if (bytes==null && embedded || bytes!=null && bytes.isNotEmpty()) View.VISIBLE else View.GONE
            buttons.getChildAt(2).visibility=if (bytes==null) View.GONE else View.VISIBLE
            picture.setImageDrawable(NoCover(track.title, look?.dark ?: true))
            if (bytes == null) {
                val bitmap = service?.cover(track, picture) {
                    if (dialog.isShowing && jpeg == null) picture.setImageBitmap(it)
                }
                if (bitmap != null) picture.setImageBitmap(bitmap)
            } else if (bytes.isNotEmpty()) {
                picture.setImageBitmap(BitmapFactory.decodeByteArray(bytes, 0, bytes.size,
                    BitmapFactory.Options().apply { inSampleSize = 2 }))
            }
        }
        val remove = button(buttons, ui(R.string.p_remove_cover)) { display(if (embedded) ByteArray(0) else null) }
        remove.contentDescription = ui(R.string.p_remove_cover)
        button(buttons, ui(R.string.p_restore_cover)) { display(null) }.contentDescription = ui(R.string.p_restore_cover)
        for (i in 0 until buttons.childCount) {
            val b=buttons.getChildAt(i) as Button
            b.layoutParams=LinearLayout.LayoutParams(-1,-2)
            b.minHeight=48.dp
            b.setSingleLine(false)
            b.background=null
            b.textSize=13f
            b.gravity=Gravity.START or Gravity.CENTER_VERTICAL
            b.setPadding(12.dp,4.dp,12.dp,4.dp)
        }
        display(draft?.jpeg)
        val sources = service?.catalogs
        val search = Button(this).apply {
            isAllCaps = false
            isEnabled = sources != null
            text = if (sources == null) ui(R.string.p_internet_access_is_off_in_settings) else ui(R.string.p_find_original_in_catalogs)
            setOnClickListener {
                val player = service ?: return@setOnClickListener
                val artist = fields[1].text.toString().trim()
                val title = fields[0].text.toString().trim()
                catalog = Catalog(this@MainActivity, player,look).also {
                    it.search(artist, if (artist.isEmpty() && title.isEmpty()) file.nameWithoutExtension else title, fields, ::display)
                }
            }
            panel.addView(this,LinearLayout.LayoutParams(-2,-2).apply { topMargin=16.dp })
        }
        if (sources!=null) panel.addView(TextView(this).apply {
            setPadding(0,8.dp,0,0)
            text=ui(R.string.p_catalog_hint, sources)
            textSize=12f
            alpha=.7f
        })
        theme.apply(root)
        val choose=buttons.getChildAt(0) as Button
        for (b in listOf(suggest,search,choose)) {
            b.minimumHeight=48.dp
            b.minHeight=48.dp
            b.setPadding(12.dp,4.dp,12.dp,4.dp)
            b.layoutParams.width=LinearLayout.LayoutParams.WRAP_CONTENT
            b.layoutParams.height=LinearLayout.LayoutParams.WRAP_CONTENT
            val symbol=when(b) {
                choose -> R.drawable.panel_image
                suggest -> R.drawable.panel_wand
                else -> R.drawable.panel_globe_search
            }
            val icon=getDrawable(symbol)?.mutate()
            icon?.setTint(theme.text)
            icon?.setBounds(0,0,16.dp,16.dp)
            b.setCompoundDrawables(icon,null,null,null)
            b.compoundDrawablePadding=8.dp
            b.backgroundTintList=null
            b.background=if (b==suggest) null else android.graphics.drawable.GradientDrawable().apply {
                cornerRadius=7.dp.toFloat()
                setStroke(1.dp,0x33808080)
            }
            b.elevation=0f
            b.stateListAnimator=null
            b.textSize=13f
        }
        save.panelAction(theme,true)
        problem.setTextColor(theme.danger)
        fun busy(value: Boolean) {
            search.isEnabled = !value && sources != null
            save.isEnabled = !value
            close.isEnabled = !value
            dialog.setCancelable(!value)
            for (i in 0 until buttons.childCount) buttons.getChildAt(i).isEnabled = !value
            fields.forEach { it.isEnabled = !value }
            stem.isEnabled = !value
            suggest.isEnabled = !value
            problem.text = ""
        }
        picked = { uri ->
            busy(true)
            java.util.concurrent.ForkJoinPool.commonPool().execute {
                val result = try {
                    readPicture(uri)
                } catch (e: Exception) {
                    runOnUiThread { busy(false); problem.text = e.reason() }
                    return@execute
                }
                runOnUiThread { if (dialog.isShowing) { busy(false); display(result) } }
            }
        }
        captureDraft = {
            if (!dialog.isShowing || !save.isEnabled) null
            else EditorDraft(track, snapshot, fields.map { it.text.toString() }, stem.text.toString(), jpeg,
                row.visibility == View.VISIBLE, scroll.scrollY)
        }
        dialog.setOnDismissListener {
            if (editor === dialog) {
                editor = null
                picked = null
                captureDraft = null
            }
            service?.cancelCover(picture)
        }
        if (draft != null) {
            if (draft.filePage) switch.getChildAt(1).performClick()
            scroll.post { scroll.scrollTo(0, draft.offset) }
            applyPicture()
        }
        save.setOnClickListener {
            val player = service ?: return@setOnClickListener
            busy(true)
            problem.text = ui(R.string.p_saving)
            val (title, artist, album, year, genre) = fields.map { it.text.toString() }
            val name = stem.text.toString()
            if (jpeg == null && name == file.nameWithoutExtension &&
                fields.indices.all { fields[it].text.toString().trim() == original.getString(it) }) {
                dialog.dismiss()
                return@setOnClickListener
            }
            val prepare = { copy: String? -> Native.saveTrack(snapshot, title, artist, album, year, genre, name, jpeg, copy) }
            fun save(write: () -> String) {
                player.saveFiles(write) { _, error ->
                    if (!dialog.isShowing || isDestroyed) return@saveFiles
                    if (error == null) dialog.dismiss()
                    else { busy(false); problem.text = error }
                }
            }
            if (!player.usesMediaStore) save { prepare(null) }
            else {
                val rows = listOf(tags.put("stem", name))
                authorize(player, rows) { error ->
                    if (error == null) save { player.files.save(rows, prepare) }
                    else { busy(false); problem.text = error }
                }
            }
        }
    }

    private fun renameFiles(player: Playback) {
        player.renamePlan { snapshot, captions, selected ->
            if (isFinishing || isDestroyed) return@renamePlan
            val builder = panelDialog(this,look).setTitle(ui(R.string.p_rename_files_from_tags))
            if (captions.isEmpty()) {
                builder.setMessage(ui(R.string.p_no_files_to_rename)).setPositiveButton(ui(R.string.p_close), null).show()
                return@renamePlan
            }
            val choices = object : BaseAdapter() {
                override fun getCount()=captions.size
                override fun getItem(position:Int)=captions[position]
                override fun getItemId(position:Int)=position.toLong()
                override fun areAllItemsEnabled() = false
                override fun isEnabled(position: Int) = selected[position] >= 0
                override fun getView(position: Int, old: View?, parent: ViewGroup): View {
                    val row=old as? CheckedTextView ?: CheckedTextView(parent.context).apply {
                        gravity=Gravity.CENTER_VERTICAL
                    }
                    val enabled=isEnabled(position)
                    row.isEnabled=enabled
                    row.alpha=if (enabled) 1f else .58f
                    val (main,sub)=getItem(position)
                    row.text=android.text.SpannableStringBuilder(main).apply {
                        append("\n").append(sub)
                        setSpan(android.text.style.RelativeSizeSpan(.86f),main.length+1,length,0)
                        val color=if (enabled) look?.secondary else look?.danger
                        if (color!=null) setSpan(android.text.style.ForegroundColorSpan(color),main.length+1,length,0)
                    }
                    return row
                }
            }
            val dialog = builder.setAdapter(choices, null).setNegativeButton(ui(R.string.p_cancel), null)
                .setPositiveButton(ui(R.string.p_rename), null).show()
            val apply = dialog.getButton(AlertDialog.BUTTON_POSITIVE)
            var count = selected.count { it > 0 }
            fun update() {
                apply.isEnabled = count > 0
                apply.text = ui(R.string.p_apply_count, count)
            }
            update()
            dialog.listView.apply {
                choiceMode = ListView.CHOICE_MODE_MULTIPLE
                for (i in selected.indices) if (selected[i] > 0) setItemChecked(i, true)
                setOnItemClickListener { _, _, i, _ ->
                    val on = isItemChecked(i)
                    selected[i] = if (on) 1 else 0
                    count += if (on) 1 else -1
                    update()
                }
            }
            apply.setOnClickListener {
                dialog.dismiss()
                fun report(total: Int, error: String?) {
                    if (isFinishing || isDestroyed) return
                    val result = ui(R.string.p_files_renamed, total)
                    if (error == null) Toast.makeText(this, result, Toast.LENGTH_SHORT).show()
                    else panelDialog(this,look).setTitle(result).setMessage(error)
                        .setPositiveButton(ui(R.string.p_close), null).show()
                }
                if (!player.usesMediaStore) player.saveFiles({ Native.rename(snapshot, selected) }, done=::report)
                else {
                    val plan = JSONArray(snapshot)
                    val rows = selected.indices.filter { selected[it] > 0 }.map {
                        val row = plan.getJSONObject(it)
                        row.put("path", row.getString("from"))
                    }
                    authorize(player, rows) { error ->
                        if (error == null) player.saveFiles({ player.files.save(rows, null) }, done=::report)
                        else report(0, error)
                    }
                }
            }
        }
    }

    private fun networkControls(player:Playback,data:JSONObject,panel:LinearLayout,dialog:Appearance) {
        if (service!==player || isFinishing || isDestroyed) return
        fun check(caption: String) = android.widget.Switch(this).apply {
            minHeight=48.dp
            text = caption
            panel.addView(this)
        }
        val online = check(ui(R.string.p_internet_access)).apply { settingIcon(R.drawable.panel_globe) }
        online.isChecked = data.getBoolean("online")
        panel.addView(TextView(this).apply { text = ui(R.string.p_http_proxy_host_port); settingIcon(R.drawable.panel_tune); setPadding(0,8.dp,0,0) })
        val proxy = EditText(this).apply {
            look?.inputField(this)
            contentDescription = ui(R.string.p_http_proxy)
            hint = ui(R.string.p_no_proxy)
            setSingleLine()
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_URI
            setText(data.getString("proxy"))
            panel.addView(this,LinearLayout.LayoutParams(-1,-2).apply { setMargins(30.dp,8.dp,0,8.dp) })
        }
        val search = check(ui(R.string.p_search_apple_music)).apply { settingIcon(R.drawable.panel_globe_search) }
        panel.settingHint(ui(R.string.p_search_hint))
        val buy = check(ui(R.string.p_show_where_to_buy_the_track)).apply { settingIcon(R.drawable.panel_store) }
        var apple = data.getBoolean("apple")
        var shops = data.getBoolean("shops")
        search.setOnClickListener { apple = search.isChecked }
        buy.setOnClickListener { shops = buy.isChecked }
        fun update() {
            val on = online.isChecked
            proxy.isEnabled = on
            search.isEnabled = on
            buy.isEnabled = on
            search.isChecked = on && apple
            buy.isChecked = on && shops
        }
        update()
        online.setOnClickListener { update() }
        val save=Button(this).apply {
            isAllCaps=false
            text=ui(R.string.p_save)
            tag="panelAction"
            panel.addView(this,LinearLayout.LayoutParams(-2,-2).apply { gravity=Gravity.END })
        }
        look?.apply(panel)
        save.setOnClickListener {
            save.isEnabled = false
            online.isEnabled = false
            proxy.isEnabled = false
            search.isEnabled = false
            buy.isEnabled = false
            player.setNetwork(online.isChecked, apple, shops, proxy.text.toString()) { error ->
                if (error == null) dialog.dismiss(true)
                else {
                    Toast.makeText(player, error, Toast.LENGTH_LONG).show()
                    online.isEnabled = true
                    save.isEnabled = true
                    update()
                }
            }
        }
    }

    private lateinit var updateNotice: Button
    private var updateDialog: AlertDialog? = null
    private var renderUpdate: ((JSONObject) -> Unit)? = null
    private var announced = ""

    override fun refreshUpdates() {
        val player = service
        val data = player?.updates
        val news = data?.optJSONObject("news")
        modes.text = if (data?.optBoolean("mark") == true) "⋮•" else "⋮"
        updateNotice.visibility = if (data?.optBoolean("strip") == true) View.VISIBLE else View.GONE
        if (data == null) { updateDialog?.dismiss(); return }
        renderUpdate?.invoke(data)
        if (news == null) return
        val version = news.getString("version")
        updateNotice.text = ui(R.string.p_update, version)
        if (data.optBoolean("ring") && announced != version && updateDialog == null) {
            announced = version
            player.updateAction("shown")
            panelDialog(this,look).setTitle(ui(R.string.p_urgent_update_available))
                .setMessage("$version\n${news.optString("notes")}")
                .setPositiveButton(ui(R.string.p_view_update)) { _, _ -> showUpdates() }
                .setNegativeButton(ui(R.string.p_later), null).show()
        }
    }

    private fun showUpdates() {
        val player = service ?: return
        val data = player.updates ?: return
        val box=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setPadding(16.dp,0,16.dp,0)
        }
        val auto=android.widget.Switch(this).apply {
            text=ui(R.string.p_check_every_12_23_hours)
            textSize=14f
            minHeight=48.dp
            setOnClickListener { player.updateAction(if (isChecked) "auto" else "manual") }
            box.addView(this)
        }
        val status=TextView(this).apply {
            textSize=13f
            alpha=.74f
            setPadding(0,8.dp,0,8.dp)
            box.addView(this)
        }
        fun action(title:String,icon:Int,run:()->Unit)=TextView(this).apply {
            text=title
            settingIcon(icon)
            minHeight=48.dp
            isFocusable=true
            setOnClickListener { run() }
            box.addView(this)
        }
        val check=action(ui(R.string.p_check_now),R.drawable.panel_refresh) { player.updateAction("check") }
        val releases=action(ui(R.string.p_github_releases),R.drawable.panel_globe) {
            if (player.updates != null) try {
                startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse("https://github.com/tomon-one/pereliv/releases")))
            } catch (_: ActivityNotFoundException) {
                Toast.makeText(this, ui(R.string.p_no_browser_found), Toast.LENGTH_SHORT).show()
            }
        }
        renderUpdate = { state ->
            val busy = state.optBoolean("busy")
            check.isEnabled = !busy
            check.alpha=if (busy) .5f else 1f
            auto.isChecked = state.getBoolean("auto")
            auto.isEnabled = !busy
            val news = state.optJSONObject("news")
            val checked = state.optLong("checked", 0)
            status.text = buildString {
                appendLine(ui(R.string.p_pereliv, state.getString("version")))
                if (news != null) appendLine(ui(R.string.p_version_available, news.getString("version"), news.optString("notes")))
                when {
                    busy -> append(ui(R.string.p_checking_for_updates))
                    checked == 0L -> append(ui(R.string.p_no_checks_yet))
                    !state.getBoolean("reached") -> append(if (state.isNull("error")) ui(R.string.p_update_check_failed) else state.getString("error"))
                    else -> {
                        if (news == null) appendLine(ui(R.string.p_up_to_date))
                        val dates = java.text.DateFormat.getDateTimeInstance(java.text.DateFormat.DEFAULT, java.text.DateFormat.DEFAULT, Ui.locale)
                        append(ui(R.string.p_last_checked, dates.format(java.util.Date(checked * 1000))))
                    }
                }
            }
            releases.isEnabled = player.updates != null
            if (state.optBoolean("mark")) player.updateAction("seen")
        }
        updateDialog = panelDialog(this,look).setTitle(ui(R.string.p_updates))
            .setView(ScrollView(this).apply { addView(box) }).setPositiveButton(ui(R.string.p_close), null)
            .setOnDismissListener { renderUpdate = null; updateDialog = null }.show()
        renderUpdate?.invoke(data)
    }


    private fun TextView.afterChange(action: (CharSequence) -> Unit) {
        addTextChangedListener(object : android.text.TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
            override fun afterTextChanged(s: android.text.Editable) = action(s)
        })
    }

    private fun soundControls(player: Playback, data: IntArray, box:LinearLayout) {
        if (service !== player || isFinishing || isDestroyed) return
        box.setPadding(0,14.dp,0,0)
        var save:(()->Unit)?=null
        fun step(ms: Int) = (ms + 999) / 1000
        fun value(n: Int, old: Int) = when {
            old % 1000 == 0 || n < step(old) -> n * 1000
            n == step(old) -> old
            else -> (n - 1) * 1000
        }
        var blendStep=step(data[0])
        var normalize=data[2]!=0
        val slide=android.animation.ValueAnimator().apply { duration=150 }
        fun seconds(title: String, description: String, ms: Int, limit: Int): Triple<TextView,SettingSlider,TextView> {
            val label = TextView(this).apply {
                textSize=14f
                settingIcon(if (limit==12) R.drawable.panel_bars else R.drawable.panel_skip_previous)
            }
            fun display(n: Int) {
                val time = value(n, ms)
                val text = if (time % 1000 == 0) (time / 1000).toString() else java.text.NumberFormat.getInstance(Ui.locale).format(time / 1000.0)
                label.text = "$title · " + if (n == 0) ui(R.string.p_off) else ui(R.string.p_time_s, text)
            }
            val bar = SettingSlider(this).apply {
                max = if (ms % 1000 == 0) limit else limit + 1
                progress = step(ms)
                contentDescription = title
                display(progress)
                setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                    private var touching=false
                    override fun onProgressChanged(bar: SeekBar, n: Int, user: Boolean) {
                        if (limit==12 && user) {
                            blendStep=n
                            if (slide.isStarted) slide.end()
                        }
                        display(n)
                        if (user && !touching) save?.invoke()
                    }
                    override fun onStartTrackingTouch(bar: SeekBar) {
                        if (limit==12 && slide.isStarted) slide.end()
                        touching=true
                    }
                    override fun onStopTrackingTouch(bar: SeekBar) { touching=false; save?.invoke() }
                })
            }
            box.addView(label)
            box.addView(bar, -1, 48.dp)
            return Triple(label,bar,box.settingHint(description))
        }
        val direct = android.widget.Switch(this).apply {
            settingIcon(R.drawable.panel_album)
            text = ui(R.string.direct_pcm)
            isChecked = data[3] != 0
            minHeight = 48.dp
        }
        box.addView(direct)
        box.settingHint(ui(R.string.direct_pcm_hint))
        val (title,blend,hint) = seconds(ui(R.string.p_crossfade), ui(R.string.p_crossfade_hint), data[0], 12)
        val (_,back) = seconds(ui(R.string.p_previous_button), ui(R.string.p_previous_hint), data[1], 10)
        val level = android.widget.Switch(this).apply {
            settingIcon(R.drawable.panel_levels)
            text = ui(R.string.p_loudness_normalization)
            isChecked = normalize && !direct.isChecked
            minHeight = 48.dp
        }
        box.addView(level)
        val levelHint=box.settingHint(ui(R.string.p_normalization_hint))
        // Затемняем элементы переключателя по отдельности, без слоя на всю ширину.
        level.forceHasOverlappingRendering(false)
        var active=if (direct.isChecked) 0f else 1f
        fun drawEffects(amount:Float) {
            active=amount
            val opacity=.55f+.45f*amount
            title.alpha=opacity
            blend.transition(blendStep*amount,opacity)
            level.alpha=opacity
            hint.alpha=.74f*opacity
            levelHint.alpha=.74f*opacity
        }
        slide.addUpdateListener { drawEffects(it.animatedValue as Float) }
        fun updateControls(animate:Boolean) {
            val locked=direct.isChecked
            slide.cancel()
            blend.isEnabled=!locked
            blend.progress=if (locked) 0 else blendStep
            level.isEnabled=!locked
            level.isChecked=normalize && !locked
            if (!animate) level.jumpDrawablesToCurrentState()
            val target=if (locked) 0f else 1f
            if (animate && target!=active) {
                slide.setFloatValues(active,target)
                slide.start()
            } else drawEffects(target)
        }
        updateControls(false)
        save={
            if (service===player) player.setSound(value(blendStep,data[0]),value(back.progress,data[1]),normalize,direct.isChecked)
        }
        direct.setOnCheckedChangeListener { _,_ ->
            updateControls(look?.motion==true)
            save()
        }
        level.setOnCheckedChangeListener { _,on ->
            if (level.isEnabled && normalize!=on) {
                normalize=on
                save()
            }
        }
        look?.apply(box)
    }

    private fun about() {
        panelDialog(this,look).setTitle(ui(R.string.p_about))
            .setMessage(ui(R.string.p_about_details))
            .setPositiveButton(ui(R.string.p_close), null)
            .setNegativeButton(ui(R.string.p_source_code)) { _, _ ->
                try { startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse("https://github.com/tomon-one/pereliv"))) }
                catch (_: ActivityNotFoundException) {
                    Toast.makeText(this, ui(R.string.p_no_browser_installed), Toast.LENGTH_LONG).show()
                }
            }
            .setNeutralButton(ui(R.string.p_licenses)) { _, _ ->
                val parts = Native.notices().split("\n\n" + "=".repeat(60) + "\n\n")
                val titles = parts.map { it.substringBefore('\n') }.toTypedArray()
                panelDialog(this,look).setTitle(ui(R.string.p_licenses)).setItems(titles) { _, i ->
                    panelDialog(this,look).setMessage(parts[i]).setPositiveButton(ui(R.string.p_close), null).show()
                }.show()
            }.show()
    }

    private var prepared:Appearance?=null
    private fun appearance()=Appearance(this,screen,::modeOptions) { patch -> service?.changeLook(patch) }.also { dialog ->
        dialog.controls(listOf(shuffle,previous,play,next,repeat)) {
            service?.stopPlayer()
            finishAndRemoveTask()
        }
    }

    private var preloadStep:Runnable?=null
    private var preloadPaused=false

    override fun onUserInteraction() {
        preloadPaused=true
        super.onUserInteraction()
    }

    private fun stopPreload() {
        screen.removeCallbacks(preloadStep ?: return)
        preloadStep=null
        grid.setOnScrollListener(null)
    }

    private fun preloadSettings() {
        fun whenIdle(delay:Long=0,action:()->Unit) {
            val step=object:Runnable {
                override fun run() {
                    android.os.Looper.myQueue().addIdleHandler {
                        if (preloadStep===this && !preloadPaused && resumed && hasWindowFocus() && design==null)
                            action()
                        false
                    }
                }
            }
            preloadStep=step
            screen.postOnAnimationDelayed(step,delay)
        }
        // Продолжаем с прерванного шага только после остановки списка, включая инерцию.
        grid.setOnScrollListener(object:AbsListView.OnScrollListener {
            override fun onScroll(view:AbsListView,first:Int,count:Int,total:Int) {}
            override fun onScrollStateChanged(view:AbsListView,state:Int) {
                val step=preloadStep ?: return
                preloadPaused=state!=AbsListView.OnScrollListener.SCROLL_STATE_IDLE
                screen.removeCallbacks(step)
                if (!preloadPaused) screen.postOnAnimationDelayed(step,400)
            }
        })
        whenIdle(400) {
            val theme=look ?: return@whenIdle stopPreload()
            val dialog=appearance()
            prepared=dialog
            whenIdle {
                dialog.display(theme)
                whenIdle {
                    dialog.measure()
                    stopPreload()
                }
            }
        }
    }

    private var settingsTab = -1

    private fun modeMenu(tab:Int=0) {
        if (service?.recovery != null) {
            offered = null
            refresh()
            return
        }
        val player = service ?: return
        val state = player.state
        val theme=look ?: return
        if (design!=null) return
        stopPreload()
        val dialog=prepared ?: appearance()
        prepared=null
        dialog.display(theme)
        design=dialog
        watchBack()
        seek.suspendFrames()
        // SurfaceView волны рисуется поверх окна даже при смене темы позади настроек.
        seek.strip.visibility=View.INVISIBLE
        dialog.onDismiss={
            if (design===dialog) {
                design=null
                seek.strip.visibility=View.VISIBLE
                watchBack()
                if (resumed && !isDestroyed) refresh()
            }
        }
        dialog.options(player)
        dialog.playback(items.getOrNull(selected),small.drawable,state)
        dialog.show(tab)
    }

    private fun modeOptions(dialog:Appearance, player:Playback, tab:Int) {
        val state = player.state
        fun option(title: String, words: String = "", checked: ((State) -> Boolean)? = null, symbol:Int=R.drawable.panel_box, action: () -> Unit) {
            val nested=tab==5 || tab==1
            dialog.option(tab,title,words,checked,symbol) {
                if (!nested) dialog.dismiss(true)
                if (service === player) action()
            }
        }
        when (tab) {
            1 -> {
                if (state != null) collectionOptions(player) { title, words, symbol, action ->
                    option(title, words, symbol=symbol, action=action)
                }
            }
            2 -> if (state != null) {
                val sound=dialog.group(tab,ui(R.string.p_sound_keywords)+" "+ui(R.string.direct_pcm))
                dialog.whenShown(sound) {
                    player.soundSettings { if (design===dialog) soundControls(player,it,sound) }
                }
                // При перечислении устройств cpal вызывает AudioDeviceInfo.getAddress() с API 28.
                if (android.os.Build.VERSION.SDK_INT >= 28) dialog.audioOutput(tab,player)
                val minutes = listOf(0, 1, 5, 15, 30, 45, 60, 90, 120)
                val labels = minutes.map { if (it == 0) ui(R.string.p_off) else ui(R.string.p_time_min, it) }
                fun active() = minutes.indexOf(player.sleepMinutes).coerceAtLeast(0)
                val update = dialog.choice(tab, ui(R.string.sleep_timer), "", labels, active(), R.drawable.panel_moon) {
                    if (service === player) player.scheduleSleep(minutes[it])
                }
                dialog.syncSleep = { update(active()) }
                fun item(caption: String, action: Action, checked: ((State) -> Boolean)? = null) {
                    val symbol=when(action) {
                        Action.SHUFFLE, Action.SHUFFLE_UPCOMING -> R.drawable.panel_shuffle
                        Action.REPEAT_ONE -> R.drawable.panel_repeat_one
                        else -> R.drawable.panel_repeat
                    }
                    option(caption, checked=checked, symbol=symbol) { player.send(action) }
                }
                if (listIndex >= 0 && state.source != listIndex) {
                    option(ui(R.string.p_continue_from_list), symbol=R.drawable.panel_playlist) { player.send(Action.USE_LIST, list = listIndex) }
                }
                item(ui(R.string.p_shuffle), Action.SHUFFLE) { it.shuffled }
                item(ui(R.string.p_shuffle_upcoming_tracks), Action.SHUFFLE_UPCOMING)
                item(ui(R.string.p_repeat_off), Action.REPEAT_OFF) { it.repeat == 0 }
                item(ui(R.string.p_repeat_all), Action.REPEAT_ALL) { it.repeat == 1 }
                item(ui(R.string.p_repeat_one), Action.REPEAT_ONE) { it.repeat == 2 }
            }
            3 -> {
                if (player.displayOptions!=null) {
                    val info=dialog.group(tab,ui(R.string.p_library_keywords))
                    val title=TextView(this).apply {
                        settingIcon(R.drawable.panel_library)
                        text=ui(R.string.p_in_library)
                        textSize=14f
                        setPadding(0,8.dp,0,4.dp)
                    }
                    info.addView(title)
                    val details=info.settingHint("")
                    dialog.whenShown(info) {
                        player.librarySummary { if (design===dialog) details.text=it }
                    }
                    option(ui(R.string.p_refresh_library), symbol=R.drawable.panel_refresh) { player.refreshLibrary(false) }
                    if (player.shared) {
                        option(ui(R.string.p_open_file), symbol=R.drawable.panel_folder, action=::selectAudio)
                        if (player.usesMediaStore) option(ui(R.string.p_music_tree), "APE WavPack ZVELL", symbol=R.drawable.panel_folder) {
                            try { startActivityForResult(MusicTree.picker(), 10) }
                            catch (_: ActivityNotFoundException) {
                                Toast.makeText(this, ui(R.string.p_no_file_picker_installed), Toast.LENGTH_LONG).show()
                            }
                        }
                    }
                    option(ui(R.string.p_reread_tags_for_all_files), symbol=R.drawable.panel_library) { player.refreshLibrary(true) }
                    if (player.readErrors.isNotEmpty())
                        option(ui(R.string.p_read_errors_count, player.readErrors.size), symbol=R.drawable.panel_alert) { errors.performClick() }
                    if (player.usesMediaStore) {
                        dialog.choice(tab,ui(R.string.p_file_deletion),ui(R.string.p_permanent_trash),listOf(ui(R.string.p_move_to_trash),ui(R.string.p_permanently)),
                            if (player.eraseNow) 1 else 0) { i ->
                            if (service===player) player.setPermanent(i==1)
                        }
                    }
                }
                layoutOptions?.let { prefs ->
                    val height=dialog.group(tab,ui(R.string.p_row_height_keywords))
                    dialog.whenShown(height) {
                        val caption=TextView(this).apply {
                            settingIcon(R.drawable.panel_line_spacing)
                            text=ui(R.string.p_row_height, prefs.row)
                            setPadding(0,8.dp,0,0)
                        }
                        height.addView(caption)
                        height.addView(SettingSlider(this).apply {
                            contentDescription=ui(R.string.p_row_height_label)
                            max=24
                            progress=(prefs.row-36).coerceIn(0,24)
                            setOnSeekBarChangeListener(object:SeekBar.OnSeekBarChangeListener {
                                var dragging=false
                                fun set(n:Int) {
                                    if (service!==player || prefs.row==n) return
                                    prefs.row=n
                                    player.saveLayout("rowHeight",n)
                                    if (listening) arrange()
                                }
                                override fun onProgressChanged(view:SeekBar,n:Int,user:Boolean) {
                                    caption.text=ui(R.string.p_row_height, 36+n)
                                    if (user && !dragging) set(36+n)
                                }
                                override fun onStartTrackingTouch(view:SeekBar) {dragging=true}
                                override fun onStopTrackingTouch(view:SeekBar) {dragging=false;set(36+view.progress)}
                            })
                        },-1,48.dp)
                        look?.apply(height)
                    }
                    val choices=listOf(ui(R.string.p_automatic),"2","3","4","5","6","7","8")
                    dialog.choice(tab,ui(R.string.p_grid_columns),ui(R.string.p_columns_library),choices,(prefs.columns-1).coerceIn(0,7)) { i ->
                        if (service===player) {
                            prefs.columns=if (i==0) 0 else i+1
                            player.saveLayout("columns",prefs.columns)
                            if (!listening) arrange()
                        }
                    }
                }
                if (!player.shared) {
                    option(ui(R.string.p_open_music_folder), symbol=R.drawable.panel_folder) {
                        if (service?.state?.playing == true) {
                            Toast.makeText(this, ui(R.string.p_pause_playback_first), Toast.LENGTH_SHORT).show()
                            return@option
                        }
                        requestMusic()
                    }
                } else if (photoAccess() != PhotoAccess.FULL) {
                    option(ui(R.string.p_folder_covers), ui(R.string.p_photo_access), symbol=R.drawable.panel_image) {
                        panelDialog(this,look).setTitle(ui(R.string.p_photo_access_label))
                            .setMessage(ui(R.string.p_photo_access_hint))
                            .setPositiveButton(ui(R.string.p_continue)) { _, _ ->
                                val photos = if (Build.VERSION.SDK_INT >= 34)
                                    arrayOf(permission.READ_MEDIA_IMAGES, permission.READ_MEDIA_VISUAL_USER_SELECTED)
                                else arrayOf(permission.READ_MEDIA_IMAGES)
                                requestPermissions(photos, 6)
                            }
                            .setNegativeButton(ui(R.string.p_cancel), null).show()
                    }
                }
                if (state != null) option(ui(R.string.p_rename_files_from_tags), symbol=R.drawable.panel_rename) {
                    service?.let(::renameFiles)
                }
            }
            4 -> {
                if (state!=null) {
                    val network=dialog.group(tab,ui(R.string.p_network_keywords))
                    dialog.whenShown(network) {
                        player.networkSettings { if (design===dialog) networkControls(player,it,network,dialog) }
                    }
                }
            }
            5 -> {
                dialog.choice(tab,ui(R.string.language),ui(R.string.language_search),
                    Ui.options(),Ui.selected(this)) { index ->
                    val previous=Ui.locale.language
                    Ui.select(this,index)
                    Ui.start(application)
                    // Пересоздаём только окно. Служба воспроизведения продолжает играть.
                    if (Ui.locale.language!=previous) {
                        dialog.dismiss()
                        recreate()
                    }
                }
                if (player.displayOptions != null) {
                    option(ui(R.string.p_clear_data), ui(R.string.p_clear_data_keywords), symbol=R.drawable.panel_broom) {
                        val labels = arrayOf(ui(R.string.p_cover_cache), ui(R.string.p_loudness_measurements), ui(R.string.p_custom_order), ui(R.string.favorite_name), ui(R.string.p_playlists))
                        val selected = booleanArrayOf(true, false, false, false, false)
                        panelDialog(this,look).setTitle(ui(R.string.p_what_should_be_cleared))
                            .setMultiChoiceItems(labels, selected) { box, i, on ->
                                selected[i] = on
                                (box as AlertDialog).getButton(AlertDialog.BUTTON_POSITIVE).isEnabled = selected.any { it }
                            }
                            .setPositiveButton(ui(R.string.p_clear)) { _, _ ->
                                val picked = labels.indices.filter { selected[it] }
                                val mask = picked.sumOf { 1 shl it }
                                if (mask in 1..3) player.clearData(mask)
                                else if (mask > 0) panelDialog(this,look).setTitle(ui(R.string.p_clear_data_confirm))
                                    .setMessage(picked.joinToString("\n") { labels[it] } + ui(R.string.p_your_music_files_will_be_kept))
                                    .setPositiveButton(ui(R.string.p_delete)) { _, _ -> player.clearData(mask) }
                                    .setNegativeButton(ui(R.string.p_cancel), null).show()
                            }.setNegativeButton(ui(R.string.p_cancel), null).show()
                    }
                    option(ui(R.string.p_reset_all_settings), ui(R.string.p_data_defaults), symbol=R.drawable.panel_reset) {
                        panelDialog(this,look).setTitle(ui(R.string.p_reset_settings))
                            .setMessage(ui(R.string.p_reset_hint))
                            .setPositiveButton(ui(R.string.p_reset)) { _, _ ->
                                dialog.dismiss(true)
                                player.resetSettings { if (!isFinishing && !isDestroyed) recreate() }
                            }
                            .setNegativeButton(ui(R.string.p_cancel), null).show()
                    }
                }
                if (player.displayOptions != null) option(ui(R.string.p_player_log), ui(R.string.p_log_keywords), symbol=R.drawable.panel_receipt) {
                    player.journal { data ->
                        if (service !== player) return@journal
                        val flags = data.getInt("flags")
                        val selected = booleanArrayOf(flags and 1 != 0, flags and 2 != 0)
                        val size = android.text.format.Formatter.formatShortFileSize(Ui.context, data.getLong("size"))
                        panelDialog(this,look).setTitle(ui(R.string.p_log, size))
                            .setMultiChoiceItems(arrayOf(ui(R.string.p_verbose), ui(R.string.p_detailed_log_hint)), selected) { _, i, on -> selected[i] = on }
                            .setPositiveButton(ui(R.string.p_apply)) { _, _ ->
                                player.journal((if (selected[0]) 1 else 0) + (if (selected[1]) 2 else 0))
                            }
                            .setNeutralButton(ui(R.string.p_save_and_share)) { _, _ ->
                                val file = Intent(Intent.ACTION_CREATE_DOCUMENT).setType("text/plain")
                                    .addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_TITLE, "journal.txt")
                                try { startActivityForResult(file, 6) }
                                catch (_: ActivityNotFoundException) {
                                    Toast.makeText(this, ui(R.string.p_no_file_picker_installed), Toast.LENGTH_LONG).show()
                                }
                            }.setNegativeButton(ui(R.string.p_cancel), null).show()
                    }
                }
                option(ui(R.string.p_about_action), ui(R.string.p_about_keywords), symbol=R.drawable.panel_badge) { about() }
                if (player.updates != null) option(ui(R.string.p_updates_action), ui(R.string.p_updates_keywords), symbol=R.drawable.panel_update) {
                    showUpdates()
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        Ui.start(application)
        @Suppress("DEPRECATION")
        pendingDraft = lastNonConfigurationInstance as? EditorDraft
        // До первой выдачи библиотеки выбор хранится только в настройках.
        restore = savedInstanceState?.takeIf { it.containsKey("queue") }
        askingMusic = savedInstanceState?.getBoolean("askingMusic") == true
        openAudio = if (savedInstanceState == null) intent.takeIf { it.action == Intent.ACTION_VIEW }?.data
            else savedInstanceState.getString("openAudio")?.let(android.net.Uri::parse)
        journalUri = savedInstanceState?.getString("journalUri")?.let(android.net.Uri::parse)
        playlistFile = savedInstanceState?.getString("playlistFile")
        coverList = savedInstanceState?.getString("coverList")
        coverUri = savedInstanceState?.getString("coverUri")?.let(android.net.Uri::parse)
        settingsTab = savedInstanceState?.getInt("settingsTab", -1) ?: -1
        collection = savedInstanceState?.getString("transferUri")?.let {
            android.net.Uri.parse(it) to savedInstanceState.getBoolean("importing")
        }
        val root = object:ThemeLayout(this@MainActivity) {
            override fun onMeasure(width:Int,height:Int) {
                // Клавиатура уже уменьшила окно. Освобождаем место до измерения списка.
                val room=MeasureSpec.getSize(height)-paddingTop-paddingBottom
                val reduced=room+100.dp<resources.configuration.screenHeightDp.dp
                panel?.visibility=if (query.isShown && reduced && room<440.dp) View.GONE else View.VISIBLE
                super.onMeasure(width,height)
            }
        }.apply {
            setOnApplyWindowInsetsListener { view, insets ->
                if (Build.VERSION.SDK_INT >= 30) {
                    val bars = insets.getInsets(WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout())
                    view.setPadding(bars.left + 8.dp, bars.top, bars.right + 8.dp, bars.bottom)
                } else {
                    @Suppress("DEPRECATION")
                    view.setPadding(insets.systemWindowInsetLeft + 8.dp, insets.systemWindowInsetTop,
                        insets.systemWindowInsetRight + 8.dp, insets.systemWindowInsetBottom)
                }
                insets
            }
        }
        val tabs=LinearLayout(this).apply {
            gravity=Gravity.CENTER_VERTICAL
            setBackgroundColor(0x16000000)
        }
        sort=glyph(tabs,R.drawable.panel_chevron,ui(R.string.p_order)) { sortMenu() }.apply { rotation=90f }
        direction=glyph(tabs,R.drawable.panel_arrow_up,ui(R.string.p_reverse_order)) {
            val player=service ?: return@glyph
            val list=if (adding) -1 else listIndex
            val current=if (list>=0) player.listSort else player.librarySort
            player.collection("sort",list,if (current.startsWith("-")) 0 else 1,current.removePrefix("-"))
        }
        lists=button(tabs,ui(R.string.p_library)) { sortMenu() }.apply {
            background=null
            minWidth=0
            textSize=13f
            setPadding(12.dp,0,0,0)
            gravity=Gravity.CENTER_VERTICAL
            setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
        }
        // Слева источник и порядок, справа два вида с общей подвижной подсветкой.
        tabs.removeView(lists)
        tabs.addView(lists,0)
        val narrow=resources.configuration.screenWidthDp<360
        sort.layoutParams.width=if (narrow) 22.dp else 24.dp
        direction.layoutParams.width=if (narrow) 30.dp else 34.dp
        views=SwitchStrip(this)
        library=glyph(views,R.drawable.panel_grid,ui(R.string.p_grid),true) { setView(false,false) }
        layout=glyph(views,R.drawable.panel_album,ui(R.string.p_listening),true) { setView(true,false) }
        views.select(0)
        tabs.addView(views,if (narrow) 70.dp else 82.dp,38.dp)
        search=glyph(tabs,R.drawable.panel_search,ui(R.string.p_search)) {
            if (expanded || showingQueue || listIndex>=0) show()
            searchMode(!searching)
        }
        queue=glyph(tabs,R.drawable.panel_playlist,ui(R.string.p_queue_favorites_and_playlists)) { openDrawer() }
        modes=glyph(tabs,R.drawable.panel_settings,ui(R.string.p_settings)) { modeMenu() }
        // Сначала показываем нажатие. Если палец ещё на кнопке, готовим окно до отпускания.
        val prepare=Runnable {
            val theme=look ?: return@Runnable
            if (resumed && modes.isPressed && design==null && prepared==null) {
                prepared=appearance().also { it.display(theme) }
            }
        }
        modes.setOnTouchListener { view,event ->
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    stopPreload()
                    if (prepared==null) view.postOnAnimation { view.post(prepare) }
                }
                MotionEvent.ACTION_CANCEL -> prepared=null
                MotionEvent.ACTION_UP -> {
                    // Быстрый тап по готовому окну не должен ждать кадр только ради отпускания.
                    if (prepared!=null && view.isPressed && event.eventTime-event.downTime<ViewConfiguration.getTapTimeout()) {
                        view.cancelLongPress()
                        view.isPressed=false
                        view.performClick()
                        return@setOnTouchListener true
                    }
                    view.postDelayed({ prepared=null },160)
                }
            }
            false
        }
        root.addView(tabs,-1,48.dp)
        root.addView(View(this).apply { setBackgroundColor(0x22808080) },-1,1.dp)
        tools = LinearLayout(this).apply { gravity = Gravity.CENTER_VERTICAL }
        source=TextView(this).apply {
            text=ui(R.string.p_library)
            setSingleLine()
            ellipsize=TextUtils.TruncateAt.END
            isFocusable=true
            setPadding(12.dp,0,8.dp,0)
            compoundDrawablePadding=6.dp
            val arrow=android.graphics.drawable.RotateDrawable().apply {
                drawable=context.getDrawable(R.drawable.panel_chevron)?.mutate()
                fromDegrees=90f
                toDegrees=90f
                level=10000
                setBounds(0,0,16.dp,16.dp)
            }
            setCompoundDrawables(null,null,arrow,null)
            gravity=Gravity.CENTER_VERTICAL
            textSize=14f
            setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
            setOnClickListener { listMenu() }
        }
        tools.addView(source,LinearLayout.LayoutParams(-2,44.dp))
        query = EditText(this).apply {
            isSingleLine = true
            textSize = 14f
            afterChange { filterLibrary() }
        }
        tools.addView(query, LinearLayout.LayoutParams(0,40.dp,3f).apply { setMargins(12.dp,0,12.dp,0) })
        manage = button(tools, ui(R.string.p_actions)) { if (adding) show(list = listIndex) else manageList() }
        manage.layoutParams=LinearLayout.LayoutParams(0,-1,1f).apply { marginEnd=8.dp }
        manage.background=null
        manage.stateListAnimator=null
        manage.gravity=Gravity.END or Gravity.CENTER_VERTICAL
        manage.textSize=13f
        root.addView(tools,-1,48.dp)
        errors = Button(this).apply {
            isAllCaps = false
            visibility = View.GONE
            setOnClickListener {
                val messages = service?.readErrors ?: return@setOnClickListener
                panelDialog(this@MainActivity,look).setTitle(ui(R.string.p_read_errors_label))
                    .setAdapter(ArrayAdapter(context, android.R.layout.simple_list_item_1, messages), null)
                    .setPositiveButton(ui(R.string.p_close), null).show()
            }
        }
        root.addView(errors)
        updateNotice = Button(this).apply {
            visibility = View.GONE
            isAllCaps = false
            setOnClickListener { service?.updateAction("closed"); showUpdates() }
        }
        root.addView(updateNotice)
        val shortScreen = resources.configuration.let { it.screenWidthDp >= 540 && it.screenHeightDp < 400 }
        grid = object : GridView(this) {
            override fun onMeasure(width: Int, height: Int) {
                val next = MeasureSpec.getSize(height)
                if (next != gridHeight) {
                    gridHeight = next
                    for (i in 0 until childCount) (getChildAt(i) as Tile).fitGrid(next)
                }
                super.onMeasure(width, height)
            }
            override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
                super.onLayout(changed, left, top, right, bottom)
                if (anchor < 0) return
                val child = getChildAt(anchor - firstVisiblePosition)
                anchor = -1
                if (child != null) scrollListBy(child.top - anchorTop.coerceAtLeast(1 - child.height))
            }
        }.apply {
            numColumns = GridView.AUTO_FIT
            columnWidth = 152.dp
            if (shortScreen) setPadding(8.dp,0,8.dp,4.dp) else setPadding(8.dp,7.dp,8.dp,8.dp)
            clipToPadding=false
            setRecyclerListener { view ->
                val art = (view as Tile).art
                if (seek.marker===art.foreground) seek.marker=null
                art.tag = null
                service?.cancelCover(art)
            }
            adapter = this@MainActivity.adapter
            setOnItemClickListener { _, _, index, _ ->
                if (adding) {
                    service?.collection("add", listIndex, trackIndex(index)) {
                        Toast.makeText(this@MainActivity, ui(R.string.p_track_added_to_playlist), Toast.LENGTH_SHORT).show()
                    }
                    return@setOnItemClickListener
                }
                val action = when {
                    showingQueue -> Action.PLAY_QUEUED
                    listIndex >= 0 -> Action.PLAY_LIST
                    else -> Action.SELECT
                }
                val at = if (action == Action.SELECT) trackIndex(index) else index
                service?.send(action, at.toLong(), list = listIndex, results = matches)
            }
            setOnItemLongClickListener { _, tile, position, _ ->
                val visible = visibleOrder
                if (!adding && query.text.isBlank()) {
                    tile.startDragAndDrop(null, dragShadow(tile), Drag(grid, visible, items, position), View.DRAG_FLAG_OPAQUE)
                } else {
                    trackMenu(trackIndex(position))
                    true
                }
            }
            acceptTracks({ visibleOrder }) { from,to ->
                if (to==from) { trackMenu(trackIndex(to)); true }
                else move(from,to)
            }
        }
        val body = LinearLayout(this)
        artwork = ImageView(this).apply {
            visibility = View.GONE
            contentDescription = ui(R.string.p_full_size_cover)
            setOnClickListener { setView(listening, !expanded) }
            setOnLongClickListener { currentMenu() }
        }
        body.addView(artwork, LinearLayout.LayoutParams(0, -1, 1f))
        body.addView(grid, LinearLayout.LayoutParams(0, -1, 1f))
        root.addView(body, LinearLayout.LayoutParams(-1, 0, 1f))
        show()
        val deck=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setPadding(0,0,0,9.dp)
        }
        root.panel=deck
        root.addView(deck, LinearLayout.LayoutParams(-1,-2).apply { setMargins(8.dp,0,8.dp,8.dp) })
        val status=LinearLayout(this).apply { setPadding(16.dp,0,16.dp,0) }
        status.gravity = Gravity.CENTER_VERTICAL
        small = ImageView(this).apply {
            contentDescription = ui(R.string.p_now_playing)
            setOnClickListener { setView(listening, !expanded) }
            setOnLongClickListener { currentMenu() }
            background=android.graphics.drawable.GradientDrawable().apply {
                setColor(0x10808080)
                cornerRadius=6.dp.toFloat()
            }
            clipToOutline=true
            scaleType=ImageView.ScaleType.CENTER_CROP
        }
        status.addView(small,LinearLayout.LayoutParams(40.dp,40.dp).apply { marginEnd=12.dp })
        val captions=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setOnLongClickListener { currentMenu() }
            setOnClickListener {
                if (expanded) setView(listening, false)
                val at = visibleOrder?.indexOf(selected) ?: selected
                if (at >= 0) scrollToRow(at, grid.height/3)
                else show(showQueue = true)
            }
        }
        label = TextView(this).apply {
            textSize=13f
            text = ui(R.string.p_loading_library)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
        }
        subtitle=TextView(this).apply {
            textSize=12f
            setSingleLine()
            ellipsize=TextUtils.TruncateAt.END
            visibility=View.GONE
        }
        captions.addView(label,-1,-2)
        captions.addView(subtitle,-1,-2)
        status.addView(captions, LinearLayout.LayoutParams(0, -2, 1f).apply { marginEnd=8.dp })
        elapsed = TextView(this).apply {
            textSize=12f
            setSingleLine()
            gravity = Gravity.CENTER
            minHeight = 48.dp
            minWidth = 48.dp
            setOnClickListener {
                val prefs = layoutOptions ?: return@setOnClickListener
                val player = service ?: return@setOnClickListener
                val state = player.state ?: return@setOnClickListener
                prefs.clock = (prefs.clock + 1) % 3
                player.saveLayout("clock", prefs.clock)
                displayTime(state, true)
            }
        }
        status.addView(elapsed)
        heart=glyph(status,R.drawable.panel_heart,ui(R.string.p_add_to_favorites)) {
            val favorites=playlists.firstOrNull()?.tracks ?: return@glyph
            if (selected in 0 until available) service?.collection(if (selected in favorites) "remove" else "add",0,selected)
        }
        glyph(status,R.drawable.panel_volume,ui(R.string.p_volume)) {
            getSystemService(android.media.AudioManager::class.java).adjustStreamVolume(
                android.media.AudioManager.STREAM_MUSIC,android.media.AudioManager.ADJUST_SAME,android.media.AudioManager.FLAG_SHOW_UI)
        }
        seek = object : Wave(this) {
            override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(info)
                val time = ui(R.string.p_time_of, clock(progress / 1000), clock(max / 1000))
                if (Build.VERSION.SDK_INT >= 30) {
                    info.contentDescription = ui(R.string.p_position)
                    info.stateDescription = time
                } else info.contentDescription = ui(R.string.p_position_label, time)
            }
        }.apply {
            setOnSeekBarChangeListener(seekEvents)
        }
        deck.addView(FrameLayout(this).apply {
            addView(seek, -1, -1)
            addView(seek.strip, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER_VERTICAL))
        }, -1, 25.dp)
        val controls=LinearLayout(this).apply {
            gravity=Gravity.CENTER
        }
        shuffle=glyph(controls,R.drawable.panel_shuffle,ui(R.string.p_shuffle),true) { service?.send(Action.SHUFFLE) }
        previous=glyph(controls,R.drawable.panel_skip_previous,ui(R.string.p_previous_track),true) { service?.send(Action.PREVIOUS) }
        play=glyph(controls,R.drawable.panel_play,ui(R.string.p_play),true) {
            service?.send(if (service?.state?.playing == true) Action.PAUSE else Action.PLAY)
        }
        next=glyph(controls,R.drawable.panel_skip_next,ui(R.string.p_next_track),true) { service?.send(Action.NEXT) }
        repeat=glyph(controls,R.drawable.panel_repeat,ui(R.string.p_repeat_off),true) {
            service?.send(when (service?.state?.repeat) {
                0 -> Action.REPEAT_ALL
                1 -> Action.REPEAT_ONE
                else -> Action.REPEAT_OFF
            })
        }
        if (shortScreen) {
            deck.addView(LinearLayout(this).apply {
                addView(status,LinearLayout.LayoutParams(0,-1,1f))
                addView(controls,240.dp,-1)
            },-1,56.dp)
        } else {
            deck.addView(status,-1,56.dp)
            deck.addView(controls,-1,56.dp)
        }
        screen = root
        setContentView(root)
        // Пока служба открывает профиль, оставляем системную заставку вместо серого окна.
        val splashUntil = SystemClock.uptimeMillis() + 1_000
        root.viewTreeObserver.addOnPreDrawListener(object : ViewTreeObserver.OnPreDrawListener {
            override fun onPreDraw(): Boolean {
                val player = service
                if (look == null && SystemClock.uptimeMillis() < splashUntil &&
                    player?.state == null && player?.error == null &&
                    player?.needsWelcome != true && player?.recovery == null) return false
                root.viewTreeObserver.removeOnPreDrawListener(this)
                return true
            }
        })
    }

    private fun clock(seconds: Int): String {
        val minutes = seconds / 60
        val start = if (minutes < 60) "$minutes" else "${minutes / 60}:${minutes % 60 / 10}${minutes % 10}"
        return "$start:${seconds % 60 / 10}${seconds % 10}"
    }

    private fun displayTime(state: State, force: Boolean = false) {
        val mode = layoutOptions?.clock ?: 0
        val length = state.duration.coerceAtLeast(0)
        val position = state.position.coerceIn(0, length)
        val seconds = (if (mode == 0) length - position else position) / 1000
        if (!force && displayedSeconds == seconds && displayedLength == length) return
        displayedSeconds = seconds
        displayedLength = length
        val time = clock(seconds.toInt())
        elapsed.text = when (mode) {
            0 -> "−$time"
            1 -> time
            else -> "$time / ${clock((length / 1000).toInt())}"
        }
        elapsed.contentDescription = ui(R.string.p_change_time_format_label, elapsed.text)
    }

    private fun glyph(row: LinearLayout,icon: Int,description: String,transport: Boolean=false,action: () -> Unit) =
        GlyphButton(this,icon,icon==R.drawable.panel_play).apply {
            contentDescription=description
            setOnClickListener { action() }
            val width=if (resources.configuration.screenWidthDp<350) 34.dp else 40.dp
            row.addView(this,if (transport) LinearLayout.LayoutParams(0,-1,1f) else LinearLayout.LayoutParams(width,48.dp))
        }

    private fun button(row: LinearLayout, caption: String, action: () -> Unit) =
        Button(this).apply {
            text = caption
            isAllCaps = false
            ellipsize = TextUtils.TruncateAt.END
            setPadding(4.dp, 0, 4.dp, 0)
            setSingleLine()
            setOnClickListener { action() }
            row.addView(this, LinearLayout.LayoutParams(0, -2, 1f))
        }

    private var askingMusic = false
    private var welcome: android.app.Dialog? = null

    private fun requestMusic() {
        if (granted(audioPermission)) return openMusic()
        askingMusic = true
        val permissions = if (Build.VERSION.SDK_INT < 30)
            arrayOf(audioPermission, permission.WRITE_EXTERNAL_STORAGE) else arrayOf(audioPermission)
        requestPermissions(permissions, 3)
    }

    private fun welcome() {
        if (!resumed || askingMusic || welcome != null || granted(audioPermission)) return
        val dialog=android.app.Dialog(this)
        welcome=dialog
        dialog.requestWindowFeature(Window.FEATURE_NO_TITLE)
        val dark=look?.dark ?: (resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK ==
            android.content.res.Configuration.UI_MODE_NIGHT_YES)
        val ink=look?.text ?: if (dark) 0xffebebee.toInt() else 0xff191b22.toInt()
        val panel=look?.panel ?: if (dark) 0xff1c1d21.toInt() else Color.WHITE
        val body=LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            setPadding(16.dp,16.dp,16.dp,12.dp)
        }
        fun line(words:String,main:Boolean=false) {
            body.addView(TextView(this).apply {
                text=words
                textSize=if (main) 14f else 13f
                setTextColor(ink)
                alpha=if (main) 1f else .77f
                setLineSpacing(3.dp.toFloat(),1f)
                setPadding(0,0,0,10.dp)
            })
        }
        if (service?.lostAccess == true) {
            line(ui(R.string.p_no_access_to_music), true)
            line(ui(R.string.p_restore_library_hint))
        } else {
            line(ui(R.string.p_pereliv_label))
            line(ui(R.string.p_welcome_description),true)
            line(ui(R.string.p_welcome_gestures))
        }
        if (Build.VERSION.SDK_INT>=33) {
            line(ui(R.string.p_welcome_music),true)
            line(ui(R.string.p_welcome_photos))
            line(ui(R.string.p_welcome_notifications))
        } else line(ui(R.string.p_welcome_storage),true)
        val stacked=resources.configuration.screenWidthDp < 340*resources.configuration.fontScale
        val actions=LinearLayout(this).apply { if (stacked) orientation=LinearLayout.VERTICAL }
        fun action(title:String,primary:Boolean,run:()->Unit) {
            actions.addView(TextView(this).apply {
                text=title
                textSize=13f
                setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
                setTextColor(if (primary) panel else ink)
                if (primary) background=android.graphics.drawable.GradientDrawable().apply {
                    cornerRadius=10.dp.toFloat()
                    setColor(ink)
                }
                gravity=Gravity.CENTER
                isFocusable=true
                setOnClickListener { dialog.dismiss(); run() }
                minHeight=48.dp
            },if (stacked) LinearLayout.LayoutParams(-1,-2) else LinearLayout.LayoutParams(0,-2,1f).apply {
                if (primary) marginStart=8.dp
            })
        }
        action(ui(R.string.p_silent_demo),false) { service?.openLibrary(demo=true) }
        action(ui(R.string.p_open_music),true) { requestMusic() }
        dialog.setContentView(LinearLayout(this).apply {
            orientation=LinearLayout.VERTICAL
            addView(ScrollView(context).apply { addView(body) },LinearLayout.LayoutParams(-1,-2,1f))
            actions.setPadding(16.dp,4.dp,16.dp,12.dp)
            addView(actions)
        })
        dialog.setOnCancelListener {
            if (service?.lostAccess == true) finish() else service?.openLibrary(demo=true)
        }
        dialog.setOnDismissListener { welcome=null }
        dialog.window?.apply {
            setBackgroundDrawable(android.graphics.drawable.GradientDrawable().apply {
                cornerRadius=16.dp.toFloat()
                setColor(panel)
            })
            setLayout(minOf(440.dp,resources.displayMetrics.widthPixels-32.dp),-2)
        }
        dialog.show()
    }

    private fun openMusic() {
        if (service?.shared != false || service?.state?.playing == true) return
        stopService(Intent(this, Playback::class.java))
        recreate()
    }

    private fun notificationSettings() {
        startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(code, permissions, results)
        if (code == 3) {
            askingMusic = false
            if (!granted(audioPermission) && service?.needsWelcome == true && service?.lostAccess == false)
                service?.openLibrary(demo = true)
        }
        if (results.isEmpty()) return
        if (code == 7) {
            if (SeasonNote.allowed(this)) service?.checkReminders()
            else panelDialog(this,look).setMessage(ui(R.string.p_notifications_are_off_in_android_settings))
                .setPositiveButton(ui(R.string.p_settings)) { _, _ -> notificationSettings() }
                .setNegativeButton(ui(R.string.p_close), null).show()
            return
        }
        val missing = when (code) {
            3 -> !granted(audioPermission)
            6 -> photoAccess() == PhotoAccess.NONE
            else -> return
        }
        if (missing) {
            val message = if (code == 3) ui(R.string.p_no_music_access) else ui(R.string.p_only_embedded_covers_are_available)
            panelDialog(this,look).setMessage(message)
                .setPositiveButton(ui(R.string.p_settings)) { _, _ ->
                    startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        android.net.Uri.parse("package:$packageName")))
                }.setNegativeButton(ui(R.string.p_close), null).show()
        }
    }

    private var resumed = false

    private fun checkAccess() {
        val player = service ?: return
        player.checkReminders()
        if (player.shared) player.checkPhotos()
        else if (granted(audioPermission)) openMusic()
        else if (player.needsWelcome) welcome()
    }

    override fun onResume() {
        super.onResume()
        resumed = true
        checkAccess()
        service?.state?.let { updatePlaying?.invoke(it) }
    }

    override fun onPause() {
        pausePlaying?.invoke()
        resumed = false
        super.onPause()
    }

    private val dateChanged = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            service?.checkReminders()
        }
    }

    override fun onStart() {
        super.onStart()
        registerReceiver(dateChanged, IntentFilter(Intent.ACTION_DATE_CHANGED).apply {
            addAction(Intent.ACTION_TIME_CHANGED)
            addAction(Intent.ACTION_TIMEZONE_CHANGED)
        })
        bindService(Intent(this, Playback::class.java), this, BIND_AUTO_CREATE)
    }

    override fun onDestroy() {
        welcome?.dismiss()
        editor?.dismiss()
        drawer?.dismiss()
        nowPlaying?.dismiss()
        design?.dismiss()
        super.onDestroy()
    }

    override fun onTrimMemory(level:Int) {
        stopPreload()
        prepared=null
        super.onTrimMemory(level)
    }

    override fun onStop() {
        stopPreload()
        prepared=null
        unregisterReceiver(dateChanged)
        catalog?.cancel()
        catalog = null
        seek.suspendFrames()
        service?.cancelCover(artwork)
        service?.cancelCover(small)
        artwork.tag = null
        artwork.setImageDrawable(null)
        small.tag = null
        service?.listeners?.remove(this)
        unbindService(this)
        service = null
        super.onStop()
    }

    override fun onServiceConnected(name: ComponentName, binder: IBinder) {
        service = (binder as Playback.Connection).service
        service?.refreshErrorLanguage()
        service?.listeners?.add(this)
        service?.look?.let(::displayLook)
        refreshUpdates()
        if (resumed) checkAccess()
        refresh()
    }

    private fun playerMessage(message:String) {
        subtitle.visibility=View.GONE
        label.maxLines=2
        label.setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.NORMAL)
        label.text=message
        displayedSeconds=-1
    }

    override fun onServiceDisconnected(name: ComponentName) {
        catalog?.cancel()
        catalog = null
        service = null
        refreshUpdates()
        seek.suspendFrames()
        playerMessage(ui(R.string.p_playback_service_stopped))
        elapsed.text = ""
    }

    private var offered: JSONObject? = null

    private fun restorePanel() {
        if (look == null || isDestroyed || isFinishing) return
        if (settingsTab >= 0) {
            val tab = settingsTab
            settingsTab = -1
            modeMenu(tab)
        }
        pendingDraft?.let {
            pendingDraft = null
            editTrack(it.track, it.snapshot, it)
        }
    }

    override fun refresh() {
        val player = service ?: return
        if (player.needsWelcome) return welcome()
        transferIfReady()
        val plan = player.recovery
        if (plan != null && plan !== offered) {
            offered = plan
            playerMessage(ui(R.string.p_save_interrupted_a_backup_was_kept))
            val path = plan.getJSONObject("edit").getString("path")
            val reason = plan.optString("recoveryError")
            panelDialog(this,look).setTitle(ui(R.string.p_finish_saving_this_file))
                .setMessage(if (reason.isEmpty()) path else "$reason\n\n$path")
                .setPositiveButton(ui(R.string.p_continue)) { _, _ ->
                    val row = plan.getJSONArray("rows").getJSONObject(0)
                    fun resumeWrite(error:String?) {
                        if (error != null) {
                            playerMessage(error)
                            player.postponeRecovery()
                        }
                        else player.saveFiles({ player.files.apply(plan, true) }, recovering=true) { _, issue ->
                            if (issue != null) playerMessage(issue)
                        }
                    }
                    if (player.usesMediaStore) authorize(player, listOf(row), done=::resumeWrite)
                    else resumeWrite(null)
                }.setNegativeButton(ui(R.string.p_later)) { _, _ -> player.postponeRecovery() }
                .setOnCancelListener { player.postponeRecovery() }.show()
        }
        if (errors.tag !== player.readErrors) {
            errors.tag = player.readErrors
            errors.visibility = if (player.readErrors.isEmpty()) View.GONE else View.VISIBLE
            errors.text = ui(R.string.p_read_errors_count, player.readErrors.size)
        }
        player.error?.takeIf { player.state == null }?.let {
            design?.options(player)
            seek.suspendFrames()
            if (player.tracks.isEmpty() && items.isNotEmpty()) {
                items = emptyList()
                order = IntArray(0)
                playlists = emptyList()
                selected = -1
                updateCover()
                available = 0
                seek.position(0, 0f, true)
                play.symbol=R.drawable.panel_play
                play.contentDescription=ui(R.string.p_play)
                show(remember = false)
            }
            playerMessage(it)
            elapsed.text = ""
            restorePanel()
            return
        }
        val state = player.state ?: return
        val firstLibrary = items.isEmpty() && state.available > 0
        val libraryChanged = items !== player.tracks || available != state.available
        val changed = selected != state.index
        val previousOrder = visibleOrder
        val previousList = playlists.getOrNull(listIndex)
        val redrawDrawer=drawer!=null && (changed || libraryChanged || order!==player.queue || playlists!==player.playlists)
        playlists = player.playlists
        items = player.tracks
        available = state.available
        order = player.queue
        selected = state.index
        if (redrawDrawer || displayedSource!=state.source) refreshDrawer?.invoke()
        drawerProgress?.progress=state.position.toInt()
        val saved = restore
        if (layoutOptions !== player.displayOptions) {
            if (layoutOptions==null) preloadSettings()
            val oldColumns = layoutOptions?.columns ?: 0
            layoutOptions = player.displayOptions
            displayedSeconds = -1
            val rows = layoutOptions?.listening == true
            if (rows != listening) setView(rows, false)
            else if (rows || layoutOptions?.columns != oldColumns) arrange()
        }
        design?.options(player)
        val playlistToRestore = if (!sourceLoaded && saved == null) sourcePrefs.getString("browsePlaylist", null) else null
        sourceLoaded = true
        if (saved != null) {
            restore = null
            show(saved.getBoolean("queue"), playlists.indexOfFirst { it.name == saved.getString("list") }, saved.getBoolean("adding"))
            query.setText(saved.getString("query", ""))
            if (!adding && query.text.isNotBlank()) searchMode(true)
            setView(saved.getBoolean("listening"), saved.getBoolean("expanded"))
            libraryStart = saved.getInt("library")
            libraryTop = saved.getInt("libraryTop")
            val first = saved.getInt("first")
            if (first in 0 until adapter.count) scrollToRow(first, saved.getInt("offset"))
        } else if (playlistToRestore != null) {
            show(list = playlists.indexOfFirst { it.name == playlistToRestore })
        } else if (libraryChanged || previousOrder !== visibleOrder || previousList !== playlists.getOrNull(listIndex)) {
            if (libraryChanged && query.text.isNotBlank()) {
                matches = IntArray(0)
                filterLibrary()
            }
            if (listIndex >= 0) {
                if (listIndex >= playlists.size) show()
                else {
                    source.text = if (listIndex==0) ui(R.string.favorite_name) else playlists[listIndex].name
                    saveBrowsePlaylist()
                }
            }
            adapter.notifyDataSetChanged()
            if (firstLibrary && selected in 0 until available && visibleOrder == null) {
                // Как в 0.1.1, при открытии списка оставляем две строки над текущим треком.
                val first = if (listening) (selected - 2).coerceAtLeast(0) else selected
                scrollToRow(first, grid.paddingTop)
            }
        }
        else if (changed) {
            // Смена трека не требует повторной привязки обложек и подписей.
            for (i in 0 until grid.childCount) {
                val tile = grid.getChildAt(i) as Tile
                val current = tile.art.tag === items[selected]
                if (current != tile.isActivated) {
                    tile.highlight(current)
                    tile.sendAccessibilityEvent(android.view.accessibility.AccessibilityEvent.TYPE_WINDOW_CONTENT_CHANGED)
                }
            }
        }
        if (changed || libraryChanged || small.tag == null) updateCover()
        seek.running = design==null && !expanded && look?.motion != false && state.playing && !state.held && !state.outputLost
        if (shuffle.isActivated != state.shuffled) {
            shuffle.isActivated = state.shuffled
            shuffle.setTextColor(if (state.shuffled) accent else labelColor)
            shuffle.contentDescription = if (state.shuffled) ui(R.string.p_shuffle_on) else ui(R.string.p_shuffle)
        }
        if (repeat.tag != state.repeat) {
            repeat.tag = state.repeat
            repeat.symbol=if (state.repeat==2) R.drawable.panel_repeat_one else R.drawable.panel_repeat
            repeat.isActivated=state.repeat!=0
            repeat.setTextColor(if (state.repeat == 0) labelColor else accent)
            repeat.contentDescription = when (state.repeat) {
                1 -> ui(R.string.p_repeat_all)
                2 -> ui(R.string.p_repeat_one)
                else -> ui(R.string.p_repeat_off)
            }
        }
        val error = player.error
        if (error != null) {
            seek.suspendFrames()
            playerMessage(error)
            elapsed.text = ""
        } else if (libraryChanged || changed || displayedSource != state.source || displayedSeconds < 0) {
            val item = items[selected]
            label.maxLines=1
            label.setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
            label.text=item.title
            subtitle.text=listOf(item.artist,player.currentAlbum).filter { it.isNotBlank() }.joinToString(" · ")
            subtitle.visibility=if (subtitle.text.isEmpty()) View.GONE else View.VISIBLE
            displayedSource = state.source
        }
        val lastSecond = displayedSeconds
        if (error == null) displayTime(state)
        val caption = if (state.playing) ui(R.string.p_pause) else ui(R.string.p_play)
        if (play.contentDescription!=caption) {
            play.contentDescription=caption
            play.symbol=if (state.playing) R.drawable.panel_pause else R.drawable.panel_play
        }
        val ordering=if (listIndex<0 || adding) player.librarySort else player.listSort
        updateHeading(ordering)
        if (changed || libraryChanged || heart.tag!==playlists.firstOrNull()) {
            val favorites=playlists.firstOrNull()
            heart.tag=favorites
            val liked=favorites!=null && selected in favorites.tracks
            heart.symbol=if (liked) R.drawable.panel_heart_full else R.drawable.panel_heart
            heart.contentDescription=if (liked) ui(R.string.p_remove_from_favorites) else ui(R.string.p_add_to_favorites)
            heart.isEnabled=selected in 0 until available
        }
        design?.playback(items.getOrNull(selected),small.drawable,state)
        updatePlaying?.invoke(state)
        if (!dragging) {
            seek.max = state.duration.toInt()
            seek.position(state.position.toInt(),state.level,changed || lastSecond != displayedSeconds)
        }
        restorePanel()
    }
}
