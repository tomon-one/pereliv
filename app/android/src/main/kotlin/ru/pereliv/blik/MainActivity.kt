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
        elapsed.tooltipText = if (tips) "Сменить формат времени" else null
        modes.hint("Настройки и режим воспроизведения")
        layout.hint(layout.contentDescription)
        library.hint(library.contentDescription)
        queue.hint(queue.contentDescription)
        shuffle.hint("Случайный порядок")
        repeat.hint("Сменить режим повтора")
        play.hint("Воспроизведение и пауза")
        previous.hint("Предыдущий трек")
        next.hint("Следующий трек")
        sort.hint("Сортировка треков")
        lists.hint("Сортировка треков")
        source.tooltipText=if (tips) "Выбрать библиотеку или плейлист" else null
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
            contentDescription="Свернуть"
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
            contentDescription="Обложка крупно"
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
        val like=glyph(caption,heart.symbol,"Избранное") { heart.callOnClick() }
        like.large=true
        page.addView(caption)
        val progress=Wave(this).apply {
            palette(theme.line,null)
            contentDescription="Позиция"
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
                upcoming.text=if (following==null) "" else "ДАЛЕЕ    "+following.title+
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
                if (isActivated) append("Текущий трек. ")
                append(item.title)
                if (item.artist.isNotBlank()) append(", ").append(item.artist)
            }
            info.isClickable = true
            info.addAction(AccessibilityAction(AccessibilityNodeInfo.ACTION_CLICK, "Воспроизвести"))
            val visible = visibleOrder
            info.isLongClickable = true
            info.addAction(AccessibilityAction(AccessibilityNodeInfo.ACTION_LONG_CLICK, "Меню трека"))
            if (!adding && query.text.isBlank()) {
                if (position > 0) info.addAction(AccessibilityAction(R.id.move_earlier, "Переместить выше"))
                if (position < (visible?.lastIndex ?: available-1)) info.addAction(AccessibilityAction(R.id.move_later, "Переместить ниже"))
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
        query.hint = if (adding) "Добавить треки" else "Поиск по библиотеке"
        manage.visibility = if (list >= 0) View.VISIBLE else View.GONE
        manage.text = if (adding) "Готово" else "Действия"
        watchBack()
        views.select(if (listening) 1 else 0)
        source.text=playlists.getOrNull(list)?.name ?: if (showQueue) "Очередь" else "Библиотека"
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
        val heading=when (ordering.removePrefix("-")) {
            "title" -> "Название"
            "album" -> "Альбом"
            "added" -> "Добавлено"
            "own" -> "Свой порядок"
            else -> if (resources.configuration.screenWidthDp<400) "Артист" else "Исполнитель"
        }
        if (lists.text!=heading || lists.tag!=listening) {
            lists.text=heading
            lists.tag=listening
            lists.contentDescription="Сортировка. $heading"
        }
    }

    private fun sortMenu() {
        val player = service ?: return
        val list = if (adding) -1 else listIndex
        val current = if (list >= 0) player.listSort else player.librarySort
        val by = current.removePrefix("-")
        val keys=listOf("title","artist","album","added","own")
        val labels=listOf("Название","Исполнитель","Альбом","Дата добавления","Свой порядок")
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
            hint = "Название"
            setSingleLine()
            if (op == "rename") setText(playlists[list].name)
        }
        panelDialog(this,look).setTitle(if (op == "rename") "Переименовать" else "Новый плейлист")
            .setView(FrameLayout(this).apply {
                setPadding(16.dp,8.dp,16.dp,8.dp)
                addView(field,-1,-2)
            }).setPositiveButton("Сохранить") { _, _ ->
                if (row>=0 && items.getOrNull(row)!==chosen) {
                    Toast.makeText(this,"Библиотека изменилась. Выбери трек ещё раз",Toast.LENGTH_SHORT).show()
                    return@setPositiveButton
                }
                player.collection(op, list, row, field.text.toString()) {
                    if (op != "rename" && service === player && !isDestroyed) {
                        if (created!=null) created() else show(list = player.playlists.lastIndex)
                    }
                }
            }.setNegativeButton("Отмена", null).show()
    }

    private fun manageList() {
        val player = service ?: return
        val index = listIndex
        val list = playlists.getOrNull(index) ?: return
        val actions=linkedMapOf<String,()->Unit>()
        fun option(text: String, run: () -> Unit) {
            actions[text]=run
        }
        option("Добавить треки…") { show(list = index, add = true) }
        if (index > 0) {
            option("Переименовать…") { promptList("rename") }
            option("Выбрать обложку…") {
                picked = { uri ->
                    picked = null
                    java.util.concurrent.ForkJoinPool.commonPool().execute {
                        try {
                            val jpeg = readPicture(uri)
                            runOnUiThread {
                                if (!isDestroyed && playlists.getOrNull(index) === list)
                                    player.collection("cover", index, jpeg = jpeg)
                            }
                        } catch (e: Exception) {
                            runOnUiThread { Toast.makeText(this, e.reason(), Toast.LENGTH_LONG).show() }
                        }
                    }
                }
                choosePicture { Toast.makeText(this, it, Toast.LENGTH_LONG).show() }
            }
            if (list.cover != null) option("Вернуть коллаж") { player.collection("cover", index) }
            option("Удалить плейлист…") {
                panelDialog(this,look).setTitle("Удалить «${list.name}»?")
                    .setMessage("Файлы останутся в библиотеке")
                    .setPositiveButton("Удалить") { _, _ ->
                        if (playlists.getOrNull(index) === list) player.collection("delete", index) {
                            if (!isDestroyed) show()
                        }
                    }.setNegativeButton("Отмена", null).show()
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
        val tracks=when {
            count%100 in 11..14 -> "треков"
            count%10==1 -> "трек"
            count%10 in 2..4 -> "трека"
            else -> "треков"
        }
        if (count==0) return "0 $tracks"
        var seconds=0L
        for (i in first until ids.size) seconds+=items.getOrNull(ids[i])?.seconds ?: 0
        val minutes=(seconds+30)/60
        val time=if (minutes>=60) "${minutes/60} ч ${minutes%60} мин" else "$minutes мин"
        return "$count $tracks · ${time.replace(' ','\u00a0')}"
    }

    private fun playlistRow(position:Int, old:View?, theme:Look):LinearLayout {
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
        text.text=entry?.name ?: "Новый плейлист"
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
            contentDescription="Перемешать следующие"
            palette(theme)
            setOnClickListener { service?.send(Action.SHUFFLE_UPCOMING) }
        }
        rest.addView(TextView(this).apply {
            text="ДАЛЬШЕ"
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
                remove.contentDescription=if (favorite) "Убрать из избранного" else "Убрать из очереди"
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
                1 -> "Отметь трек сердечком"
                0 -> if (!inQueue) "Очередь пуста" else ""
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
                    -2 -> "библиотеки"
                    -1 -> "очереди"
                    0 -> "избранного"
                    else -> playlists.getOrNull(index)?.name?.let { "плейлиста «$it»" } ?: "очереди"
                }
                title.text="Играет из: $origin".uppercase()
                bindTile(now,selected,0)
                progress.max=(state?.duration?.toInt() ?: 1).coerceAtLeast(1)
                progress.progress=state?.position?.toInt() ?: 0
                remaining.text=trackSummary(order,first)
                mix.visibility=if (count>1) View.VISIBLE else View.GONE
            } else title.text=if (drawerTab==1) "Открыть избранное  ·  $count   ›"
                else "Сохранить очередь как плейлист…"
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
        listOf("Очередь","Избранное","Плейлисты").forEachIndexed { i,name ->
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
        val labels=mutableListOf("Библиотека · $available","Очередь · "+order.size)
        availableLists.mapTo(labels) { "${it.name} · ${it.tracks.size}" }
        val selected=if (showingQueue) 1 else if (listIndex<0) 0 else listIndex+2
        look?.menu(source,labels,selected) { index ->
            when (index) {
                selected -> Unit
                0 -> show()
                1 -> show(showQueue=true)
                else -> {
                    val name=availableLists[index-2].name
                    val at=player.playlists.indexOfFirst { it.name==name }
                    if (at>=0) show(list=at)
                }
            }
        }
    }

    private fun collectionOptions(player: Playback, option: (String, String, Int, () -> Unit) -> Unit) {
        if (player.shared) option("Резервные копии…", "коллекция списки документы android", R.drawable.panel_box) {
            player.copySettings { flags ->
                if (service === player && !isFinishing && !isDestroyed) {
                    val checked = booleanArrayOf(flags and 1 != 0, flags and 2 != 0)
                    panelDialog(this,look).setTitle("Копии коллекции и списков")
                        .setMultiChoiceItems(arrayOf("В «Документах»", "В системной копии Android"), checked) { _, i, on ->
                            checked[i] = on
                        }
                        .setPositiveButton("Сохранить") { _, _ ->
                            player.setCopies((if (checked[0]) 1 else 0) + (if (checked[1]) 2 else 0))
                        }
                        .setNegativeButton("Отмена", null).show()
                }
            }
        }
        option("Импортировать коллекцию…", "списки плейлисты избранное темы", R.drawable.panel_download) { selectCollection(true) }
        option("Экспортировать коллекцию…", "списки плейлисты избранное темы", R.drawable.panel_arrow_up) { selectCollection(false) }
        option("Сезонные напоминания…", "уведомления праздники", R.drawable.panel_bell) {
            val allowed = SeasonNote.allowed(this)
            val active = player.reminders && allowed
            val dialog = panelDialog(this,look).setTitle("Сезонные напоминания")
                .setMessage("В первый день праздника придёт уведомление, если тема ещё не собрана.")
                .setNegativeButton("Отмена", null)
            if (player.reminders) dialog.setNeutralButton("Отключить") { _, _ -> player.setReminders(false) }
            if (!active) dialog.setPositiveButton(if (player.reminders) "Разрешить уведомления" else "Включить") { _, _ ->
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
            override fun getView(position:Int,old:View?,parent:ViewGroup):View {
                val row=playlistRow(position,old,theme)
                row.setPadding(16.dp,0,16.dp,0)
                val label=row.getChildAt(1) as TextView
                val checked=getItem(position)?.tracks?.contains(index)==true
                if (old==null) {
                    label.layoutParams=LinearLayout.LayoutParams(0,-2,1f)
                    label.compoundDrawablePadding=8.dp
                }
                val tick=if (!checked) null else getDrawable(R.drawable.panel_check)?.mutate()?.apply {
                    setBounds(0,0,22.dp,22.dp)
                    setTint(theme.accent)
                }
                label.setCompoundDrawables(null,null,tick,null)
                if (android.os.Build.VERSION.SDK_INT>=30)
                    row.stateDescription=if (position==0) null else if (checked) "Выбран" else "Не выбран"
                return row
            }
        }
        val title=trackHeader(index,track,theme,true)
        val dialog=trackSheet(title,data,theme)
        dialog.listView.setOnItemClickListener { _,row,at,_ ->
            if (service!==player || items.getOrNull(index)!==track) {
                dialog.dismiss()
                Toast.makeText(this,"Библиотека изменилась. Выбери трек ещё раз",Toast.LENGTH_SHORT).show()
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
            line("В ПЛЕЙЛИСТ",12f,false)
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
        actions["Изменить трек"] = {
            service?.edit(track) { snapshot ->
                if (!isFinishing && !isDestroyed) editTrack(track, snapshot)
            }
        }
        fun membership(list: Int, add: Boolean) {
            if (items.getOrNull(index) === track) service?.collection(if (add) "add" else "remove", list, index)
        }
        if (index < available && playlists.isNotEmpty()) {
            val favorite = index in playlists[0].tracks
            actions[if (favorite) "Убрать из избранного" else "В избранное"] = { membership(0, !favorite) }
            if (listIndex > 0 && playlists.getOrNull(listIndex)?.tracks?.contains(index)==true) {
                val list = listIndex
                actions["Убрать из плейлиста"] = { membership(list, false) }
            }
            actions["Добавить в плейлист"] = { choosePlaylists(index,track) }
        }
        if (index==selected) actions["Показать очередь"] = { drawerTab=0; openDrawer() }
        else {
            actions["Очередь"] = {}
            item("Играть следующим", Action.PLAY_NEXT)
            item("В конец очереди", Action.ADD_TO_END)
            if (index in order) item("Убрать из очереди", Action.REMOVE)
        }
        if (service?.showShops == true) {
            actions["Где поддержать исполнителя"] = {
                service?.let { player ->
                    catalog = Catalog(this, player,look).also { it.search(track.artist, track.title) }
                }
            }
        }
        if (service?.shared == true) {
            actions["Удалить файл…"] = {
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
        val favorite=labels.firstOrNull { it.endsWith("избранного") || it=="В избранное" }
        var queueOpen=false
        val options=labels.filter { it!=favorite }.toMutableList()
        val choices=object:ArrayAdapter<String>(this,android.R.layout.simple_list_item_1,options) {
            override fun getView(position:Int,recycled:View?,parent:ViewGroup):View {
                val row=super.getView(position,recycled,parent) as TextView
                val symbol=when (options[position]) {
                    "Изменить трек" -> R.drawable.panel_edit
                    "Добавить в плейлист" -> R.drawable.panel_playlist_add
                    "Очередь","Показать очередь" -> R.drawable.panel_playlist
                    "Играть следующим" -> R.drawable.panel_play_next
                    "В конец очереди" -> R.drawable.panel_play_last
                    "Где поддержать исполнителя" -> R.drawable.panel_store
                    "Удалить файл…" -> R.drawable.panel_trash
                    else -> R.drawable.panel_minus_circle
                }
                val color=if (symbol==R.drawable.panel_trash) theme.danger else theme.text
                val icon=getDrawable(symbol)?.mutate()?.apply {
                    setBounds(0,0,18.dp,18.dp)
                    setTint(if (symbol==R.drawable.panel_trash) theme.danger else theme.secondary)
                }
                row.setTextColor(color)
                val toggle=options[position]=="Очередь"
                val arrow=if (!toggle) null else android.graphics.drawable.RotateDrawable().apply {
                    drawable=getDrawable(R.drawable.panel_chevron)?.mutate()?.apply { setTint(color); alpha=170 }
                    fromDegrees=if (queueOpen) 270f else 90f
                    toDegrees=fromDegrees
                    level=10000
                    setBounds(0,0,16.dp,16.dp)
                }
                if (android.os.Build.VERSION.SDK_INT>=30)
                    row.stateDescription=if (!toggle) null else if (queueOpen) "Развёрнуто" else "Свёрнуто"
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
                if (options[position]=="Изменить трек") row.text="Изменить трек…"
                if (options[position]=="Добавить в плейлист") row.text="В плейлист…"
                return row
            }
        }
        val sheet=trackSheet(title,choices,theme)
        if (favorite!=null) {
            val icon=if (favorite=="В избранное") R.drawable.panel_heart else R.drawable.panel_heart_full
            glyph(title,icon,favorite) {
                sheet.dismiss()
                actions[favorite]?.invoke()
            }.palette(theme)
        }
        sheet.listView.setOnItemClickListener { _,_,i,_ ->
            val key=options[i]
            if (key=="Очередь") {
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
                        check(file.delete()) { "Не удалось удалить файл" }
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
        panelDialog(this,look).setTitle(if (permanent) "Удалить файл навсегда?" else "Переместить файл в корзину?")
            .setMessage(java.io.File(path).name)
            .setPositiveButton(if (permanent) "Удалить навсегда" else "В корзину") { _, _ ->
                if (service === player) remove(if (permanent) MediaAction.DELETE else MediaAction.TRASH)
            }.setNegativeButton("Отмена", null).show()
    }

    private fun authorize(player: Playback, rows: List<JSONObject>, operation: MediaAction = MediaAction.WRITE,
                          done: (String?) -> Unit) {
        if (answer != null) return done("Дождись ответа системы")
        answer = { granted -> done(if (granted) null else "Изменения отменены") }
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
    private var journalUri: android.net.Uri? = null
    private var openAudio: android.net.Uri? = null

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (intent.action == Intent.ACTION_VIEW) {
            openAudio = intent.data
            transferIfReady()
        }
    }

    private fun selectCollection(importing: Boolean): Boolean {
        val intent = Intent(if (importing) Intent.ACTION_OPEN_DOCUMENT else Intent.ACTION_CREATE_DOCUMENT)
            .addCategory(Intent.CATEGORY_OPENABLE)
        intent.type = if (importing) "*/*" else "application/octet-stream"
        if (!importing) intent.putExtra(Intent.EXTRA_TITLE, collectionName)
        try {
            startActivityForResult(intent, if (importing) 4 else 5)
        } catch (e: ActivityNotFoundException) {
            Toast.makeText(this, "Нет приложения для выбора файла", Toast.LENGTH_LONG).show()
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
            Toast.makeText(this, "Нет приложения для выбора файла", Toast.LENGTH_LONG).show()
        }
    }

    private fun transferIfReady() {
        val player = service ?: return
        if (player.state == null && player.error == null) return
        openAudio?.let { uri ->
            openAudio = null
            player.openAudio(uri)
        }
        collection?.let { (uri, importing) ->
            collection = null
            if (player.state != null) player.transfer(uri, importing)
            else Toast.makeText(this, player.error, Toast.LENGTH_LONG).show()
        }
        journalUri?.let { uri ->
            journalUri = null
            player.shareJournal(uri) {
                if (!isFinishing && !isDestroyed) {
                    val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_STREAM, uri)
                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    try { startActivity(Intent.createChooser(send, "Поделиться журналом")) }
                    catch (_: ActivityNotFoundException) {
                        Toast.makeText(this, "Журнал сохранён. Некуда отправить файл", Toast.LENGTH_LONG).show()
                    }
                }
            }
        }
    }

    @Deprecated("Системный выбор обложки и подтверждение записи")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode in 4..6 && resultCode == RESULT_OK) {
            val uri = data?.data ?: return
            if (uri.scheme != ContentResolver.SCHEME_CONTENT) {
                Toast.makeText(this, "Файл недоступен", Toast.LENGTH_LONG).show()
                return
            }
            if (requestCode == 6) journalUri = uri else collection = uri to (requestCode == 4)
            transferIfReady()
        }
        if (requestCode == 2) {
            val callback = answer
            answer = null
            callback?.invoke(resultCode == RESULT_OK)
        }
        if (requestCode == 1 && resultCode == RESULT_OK) data?.data?.let { picked?.invoke(it) }
        if (requestCode == 7 && resultCode == RESULT_OK) data?.data?.let {
            openAudio = it
            transferIfReady()
        }
    }

    private fun choosePicture(error: (String) -> Unit) {
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).setType("image/*")
            .addCategory(Intent.CATEGORY_OPENABLE)
            .putExtra(Intent.EXTRA_MIME_TYPES, arrayOf("image/jpeg", "image/png", "image/webp"))
        try { startActivityForResult(intent, 1) }
        catch (_: ActivityNotFoundException) { error("Нет приложения для выбора обложки") }
    }

    private fun readPicture(uri: android.net.Uri): ByteArray {
        require(uri.scheme == ContentResolver.SCHEME_CONTENT) { "Файл недоступен" }
        val fd = contentResolver.openFileDescriptor(uri, "r") ?: error("Нет доступа к обложке")
        return fd.use { Native.prepareCover(it.fd) }
    }

    private fun editTrack(track: Track, snapshot: String) {
        val tags = JSONObject(snapshot)
        val original = tags.getJSONArray("fields")
        val embedded = tags.getBoolean("embedded")
        val theme=look ?: return
        val dialog=android.app.Dialog(this)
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
        val close=glyph(top,R.drawable.panel_close,"Закрыть") { dialog.dismiss() }
        val captions=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL }
        captions.addView(TextView(this).apply {
            text=track.title
            textSize=16f
            setSingleLine()
            ellipsize=TextUtils.TruncateAt.END
            setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
        })
        captions.addView(TextView(this).apply { text="Изменить трек"; textSize=12f; alpha=.7f })
        top.addView(captions,LinearLayout.LayoutParams(0,-2,1f).apply { marginEnd=8.dp })
        val save=Button(this).apply {
            text="Сохранить"
            isAllCaps=false
            textSize=13f
        }
        top.addView(save)
        root.addView(top,-1,-2)
        val switch=SwitchStrip(this)
        root.addView(switch,-1,40.dp)
        val scroll=ScrollView(this)
        val body=LinearLayout(this).apply { orientation=LinearLayout.VERTICAL }
        val pages=listOf("Теги","Файл").mapIndexed { i,name ->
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
        val fields = listOf("Название", "Исполнитель", "Альбом", "Год").mapIndexed { i, caption ->
            input(panel,caption,i==3).apply {
                if (i==3) inputType=android.text.InputType.TYPE_CLASS_NUMBER
                setText(original.getString(i))
            }
        }
        val file=java.io.File(tags.getString("path"))
        val row=pages[1]
        val suffix=if (file.extension.isEmpty()) "" else "."+file.extension
        val stem=input(row,"Имя файла",suffix=suffix).apply { setText(file.nameWithoutExtension) }
        val suggest = Button(this).apply {
            isAllCaps = false
            text = "По тегам"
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
        file.parent?.let { fact("Папка",it.trimEnd('/')+"/") }
        fact("Формат",file.extension.uppercase())
        fact("Размер",tags.getString("size_label"))
        if (track.seconds>0) fact("Длительность",clock(track.seconds))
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
        button(buttons, "Выбрать обложку…") {
            choosePicture { problem.text = it }
        }.contentDescription = "Выбрать обложку"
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
        val remove = button(buttons, "Убрать обложку") { display(if (embedded) ByteArray(0) else null) }
        remove.contentDescription = "Убрать обложку"
        button(buttons, "Вернуть обложку") { display(null) }.contentDescription = "Вернуть обложку"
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
        display(null)
        val sources = service?.catalogs
        val search = Button(this).apply {
            isAllCaps = false
            isEnabled = sources != null
            text = if (sources == null) "Интернет отключён в настройках" else "Найти оригинал в каталогах"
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
            text="$sources · название, альбом, год и обложка"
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
        dialog.setOnDismissListener { picked = null; service?.cancelCover(picture) }
        save.setOnClickListener {
            val player = service ?: return@setOnClickListener
            busy(true)
            problem.text = "Сохранение…"
            val (title, artist, album, year) = fields.map { it.text.toString() }
            val name = stem.text.toString()
            if (jpeg == null && name == file.nameWithoutExtension &&
                fields.indices.all { fields[it].text.toString().trim() == original.getString(it) }) {
                dialog.dismiss()
                return@setOnClickListener
            }
            val prepare = { copy: String? -> Native.saveTrack(snapshot, title, artist, album, year, name, jpeg, copy) }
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
            val builder = panelDialog(this,look).setTitle("Назвать файлы по тегам")
            if (captions.isEmpty()) {
                builder.setMessage("Нет файлов для переименования").setPositiveButton("Закрыть", null).show()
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
            val dialog = builder.setAdapter(choices, null).setNegativeButton("Отмена", null)
                .setPositiveButton("Переименовать", null).show()
            val apply = dialog.getButton(AlertDialog.BUTTON_POSITIVE)
            var count = selected.count { it > 0 }
            fun update() {
                apply.isEnabled = count > 0
                apply.text = "Применить · $count"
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
                    val result = "Переименовано: $total"
                    if (error == null) Toast.makeText(this, result, Toast.LENGTH_SHORT).show()
                    else panelDialog(this,look).setTitle(result).setMessage(error)
                        .setPositiveButton("Закрыть", null).show()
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
        val online = check("Доступ к интернету").apply { settingIcon(R.drawable.panel_globe) }
        online.isChecked = data.getBoolean("online")
        panel.addView(TextView(this).apply { text = "HTTP-прокси · адрес:порт"; settingIcon(R.drawable.panel_tune); setPadding(0,8.dp,0,0) })
        val proxy = EditText(this).apply {
            look?.inputField(this)
            contentDescription = "HTTP-прокси"
            hint = "Без прокси"
            setSingleLine()
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_URI
            setText(data.getString("proxy"))
            panel.addView(this,LinearLayout.LayoutParams(-1,-2).apply { setMargins(30.dp,8.dp,0,8.dp) })
        }
        val search = check("Поиск в Apple Music").apply { settingIcon(R.drawable.panel_globe_search) }
        panel.settingHint("Для поиска передаются исполнитель и название")
        val buy = check("Показывать, где купить трек").apply { settingIcon(R.drawable.panel_store) }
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
            text="Сохранить"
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
        updateNotice.text = "Обновление $version"
        if (data.optBoolean("ring") && announced != version && updateDialog == null) {
            announced = version
            player.updateAction("shown")
            panelDialog(this,look).setTitle("Вышло срочное обновление")
                .setMessage("$version\n${news.optString("notes")}")
                .setPositiveButton("К обновлению") { _, _ -> showUpdates() }
                .setNegativeButton("Позже", null).show()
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
            text="Проверять каждые 12–23 часа"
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
        val check=action("Проверить сейчас",R.drawable.panel_refresh) { player.updateAction("check") }
        val releases=action("Выпуски на GitHub",R.drawable.panel_globe) {
            if (player.updates != null) try {
                startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse("https://github.com/tomon-one/pereliv/releases")))
            } catch (_: ActivityNotFoundException) {
                Toast.makeText(this, "Браузер не найден", Toast.LENGTH_SHORT).show()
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
                appendLine("Перелив ${state.getString("version")}")
                if (news != null) appendLine("Доступна версия ${news.getString("version")}\n${news.optString("notes")}")
                when {
                    busy -> append("Проверка обновлений…")
                    checked == 0L -> append("Проверки ещё не было")
                    !state.getBoolean("reached") -> append(if (state.isNull("error")) "Проверка не удалась" else state.getString("error"))
                    else -> {
                        if (news == null) appendLine("Обновлений нет")
                        append("Проверено " + java.text.DateFormat.getDateTimeInstance().format(java.util.Date(checked * 1000)))
                    }
                }
            }
            releases.isEnabled = player.updates != null
            if (state.optBoolean("mark")) player.updateAction("seen")
        }
        updateDialog = panelDialog(this,look).setTitle("Обновления")
            .setView(ScrollView(this).apply { addView(box) }).setPositiveButton("Закрыть", null)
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
        fun seconds(title: String, description: String, ms: Int, limit: Int): SeekBar {
            val label = TextView(this).apply {
                textSize=14f
                settingIcon(if (limit==12) R.drawable.panel_bars else R.drawable.panel_skip_previous)
            }
            fun display(n: Int) {
                val time = value(n, ms)
                val text = if (time % 1000 == 0) (time / 1000).toString() else (time / 1000.0).toString().replace('.', ',')
                label.text = "$title · " + if (n == 0) "выкл." else "$text с"
            }
            val bar = SettingSlider(this).apply {
                max = if (ms % 1000 == 0) limit else limit + 1
                progress = step(ms)
                contentDescription = title
                display(progress)
                setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                    private var touching=false
                    override fun onProgressChanged(bar: SeekBar, n: Int, user: Boolean) {
                        display(n)
                        if (user && !touching) save?.invoke()
                    }
                    override fun onStartTrackingTouch(bar: SeekBar) { touching=true }
                    override fun onStopTrackingTouch(bar: SeekBar) { touching=false; save?.invoke() }
                })
            }
            box.addView(label)
            box.addView(bar, -1, 48.dp)
            box.settingHint(description)
            return bar
        }
        val blend = seconds("Перелив", "Конец трека звучит вместе с началом следующего", data[0], 12)
        val back = seconds("Кнопка «Назад»", "После этого времени кнопка вернёт к началу трека", data[1], 10)
        val level = android.widget.Switch(this).apply {
            settingIcon(R.drawable.panel_levels)
            text = "Нормализация громкости"
            isChecked = data[2] != 0
            minHeight = 48.dp
        }
        box.addView(level)
        box.settingHint("Тихие и громкие треки звучат примерно на одном уровне")
        save={
            if (service===player) player.setSound(value(blend.progress,data[0]),value(back.progress,data[1]),level.isChecked)
        }
        level.setOnClickListener { save() }
        look?.apply(box)
    }

    private fun about() {
        panelDialog(this,look).setTitle("О программе")
            .setMessage("Перелив · Блик 0.2.1\nСобрано задолго до рассвета\n\nGPL 3.0 или новее")
            .setPositiveButton("Закрыть", null)
            .setNegativeButton("Исходники") { _, _ ->
                try { startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse("https://github.com/tomon-one/pereliv"))) }
                catch (_: ActivityNotFoundException) {
                    Toast.makeText(this, "Нет браузера", Toast.LENGTH_LONG).show()
                }
            }
            .setNeutralButton("Лицензии") { _, _ ->
                val parts = Native.notices().split("\n\n" + "=".repeat(60) + "\n\n")
                val titles = parts.map { it.substringBefore('\n') }.toTypedArray()
                panelDialog(this,look).setTitle("Лицензии").setItems(titles) { _, i ->
                    panelDialog(this,look).setMessage(parts[i]).setPositiveButton("Закрыть", null).show()
                }.show()
            }.show()
    }

    private var prepared:Appearance?=null
    private fun appearance()=Appearance(this,screen) { patch -> service?.changeLook(patch) }.also { dialog ->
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

    private fun modeMenu() {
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
        dialog.options { tab -> modeOptions(dialog,player,tab) }
        dialog.playback(items.getOrNull(selected),small.drawable,state)
        dialog.show()
    }

    private fun modeOptions(dialog:Appearance, player:Playback, tab:Int) {
        val state = player.state
        fun option(title: String, words: String = "", checked: Boolean? = null, symbol:Int=R.drawable.panel_box, action: () -> Unit) {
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
                val sound=dialog.group(tab,"звук перелив переход между треками кнопка назад начало трека нормализация громкости")
                dialog.whenShown(sound) {
                    player.soundSettings { if (design===dialog) soundControls(player,it,sound) }
                }
                fun item(caption: String, action: Action, checked: Boolean? = null) {
                    val symbol=when(action) {
                        Action.SHUFFLE, Action.SHUFFLE_UPCOMING -> R.drawable.panel_shuffle
                        Action.REPEAT_ONE -> R.drawable.panel_repeat_one
                        else -> R.drawable.panel_repeat
                    }
                    option(caption, checked=checked, symbol=symbol) { player.send(action) }
                }
                if (listIndex >= 0 && state.source != listIndex) {
                    option("Продолжить из списка", symbol=R.drawable.panel_playlist) { player.send(Action.USE_LIST, list = listIndex) }
                }
                item("Вперемешку", Action.SHUFFLE, state.shuffled)
                item("Перемешать следующие", Action.SHUFFLE_UPCOMING)
                item("Без повтора", Action.REPEAT_OFF, state.repeat == 0)
                item("Повторять все", Action.REPEAT_ALL, state.repeat == 1)
                item("Повторять один", Action.REPEAT_ONE, state.repeat == 2)
            }
            3 -> {
                if (player.displayOptions!=null) {
                    val info=dialog.group(tab,"в библиотеке треки обновить")
                    val title=TextView(this).apply {
                        settingIcon(R.drawable.panel_library)
                        text="В библиотеке"
                        textSize=14f
                        setPadding(0,8.dp,0,4.dp)
                    }
                    info.addView(title)
                    val details=info.settingHint("")
                    dialog.whenShown(info) {
                        player.librarySummary { if (design===dialog) details.text=it }
                    }
                    option("Обновить библиотеку", symbol=R.drawable.panel_refresh) { player.refreshLibrary(false) }
                    if (player.shared) {
                        option("Открыть файл…", symbol=R.drawable.panel_folder, action=::selectAudio)
                    }
                    option("Перечитать теги всех файлов", symbol=R.drawable.panel_library) { player.refreshLibrary(true) }
                    if (player.readErrors.isNotEmpty())
                        option("Ошибки чтения · "+player.readErrors.size, symbol=R.drawable.panel_alert) { errors.performClick() }
                    if (player.usesMediaStore) {
                        dialog.choice(tab,"Удаление файлов","навсегда корзина",listOf("В корзину","Навсегда"),
                            if (player.eraseNow) 1 else 0) { i ->
                            if (service===player) player.setPermanent(i==1)
                        }
                    }
                }
                layoutOptions?.let { prefs ->
                    val height=dialog.group(tab,"высота строки прослушивание список компактные строки")
                    dialog.whenShown(height) {
                        val caption=TextView(this).apply {
                            settingIcon(R.drawable.panel_line_spacing)
                            text="Высота строки · ${prefs.row}"
                            setPadding(0,8.dp,0,0)
                        }
                        height.addView(caption)
                        height.addView(SettingSlider(this).apply {
                            contentDescription="Высота строки"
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
                                    caption.text="Высота строки · "+(36+n)
                                    if (user && !dragging) set(36+n)
                                }
                                override fun onStartTrackingTouch(view:SeekBar) {dragging=true}
                                override fun onStopTrackingTouch(view:SeekBar) {dragging=false;set(36+view.progress)}
                            })
                        },-1,48.dp)
                        look?.apply(height)
                    }
                    val choices=listOf("Автоматически","2","3","4","5","6","7","8")
                    dialog.choice(tab,"Столбцы сетки","колонки библиотека",choices,(prefs.columns-1).coerceIn(0,7)) { i ->
                        if (service===player) {
                            prefs.columns=if (i==0) 0 else i+1
                            player.saveLayout("columns",prefs.columns)
                            if (!listening) arrange()
                        }
                    }
                }
                if (!player.shared) {
                    option("Открыть папку Music", symbol=R.drawable.panel_folder) {
                        if (service?.state?.playing == true) {
                            Toast.makeText(this, "Сначала поставь воспроизведение на паузу", Toast.LENGTH_SHORT).show()
                            return@option
                        }
                        requestMusic()
                    }
                } else if (photoAccess() != PhotoAccess.FULL) {
                    option("Обложки из папок…", "доступ к фото", symbol=R.drawable.panel_image) {
                        panelDialog(this,look).setTitle("Доступ к фото")
                            .setMessage("Нужен для обложек в папках альбомов. Встроенные обложки видны и без него.")
                            .setPositiveButton("Продолжить") { _, _ ->
                                val photos = if (Build.VERSION.SDK_INT >= 34)
                                    arrayOf(permission.READ_MEDIA_IMAGES, permission.READ_MEDIA_VISUAL_USER_SELECTED)
                                else arrayOf(permission.READ_MEDIA_IMAGES)
                                requestPermissions(photos, 6)
                            }
                            .setNegativeButton("Отмена", null).show()
                    }
                }
                if (state != null) option("Назвать файлы по тегам", symbol=R.drawable.panel_rename) {
                    service?.let(::renameFiles)
                }
            }
            4 -> {
                if (state!=null) {
                    val network=dialog.group(tab,"доступ к интернету http прокси поиск в Apple Music купить трек")
                    dialog.whenShown(network) {
                        player.networkSettings { if (design===dialog) networkControls(player,it,network,dialog) }
                    }
                }
            }
            5 -> {
                if (player.displayOptions != null) {
                    option("Очистить данные…", "кэш обложек замеры громкости свой порядок избранное плейлисты", symbol=R.drawable.panel_broom) {
                        val labels = arrayOf("Кэш обложек", "Замеры громкости", "Свой порядок", "Избранное", "Плейлисты")
                        val selected = booleanArrayOf(true, false, false, false, false)
                        panelDialog(this,look).setTitle("Что очистить?")
                            .setMultiChoiceItems(labels, selected) { box, i, on ->
                                selected[i] = on
                                (box as AlertDialog).getButton(AlertDialog.BUTTON_POSITIVE).isEnabled = selected.any { it }
                            }
                            .setPositiveButton("Очистить") { _, _ ->
                                val picked = labels.indices.filter { selected[it] }
                                val mask = picked.sumOf { 1 shl it }
                                if (mask in 1..3) player.clearData(mask)
                                else if (mask > 0) panelDialog(this,look).setTitle("Удалить безвозвратно?")
                                    .setMessage(picked.joinToString("\n") { labels[it] } + "\n\nМузыкальные файлы сохранятся.")
                                    .setPositiveButton("Удалить") { _, _ -> player.clearData(mask) }
                                    .setNegativeButton("Отмена", null).show()
                            }.setNegativeButton("Отмена", null).show()
                    }
                    option("Сбросить все настройки…", "данные по умолчанию", symbol=R.drawable.panel_reset) {
                        panelDialog(this,look).setTitle("Сбросить настройки?")
                            .setMessage("Музыка, очередь, списки и темы сохранятся. Доступ к интернету включится.")
                            .setPositiveButton("Сбросить") { _, _ -> dialog.dismiss(true); player.resetSettings() }
                            .setNegativeButton("Отмена", null).show()
                    }
                }
                if (player.displayOptions != null) option("Журнал плеера…", "подробность имена файлов адреса запросов поделиться данные", symbol=R.drawable.panel_receipt) {
                    player.journal { data ->
                        if (service !== player) return@journal
                        val flags = data.getInt("flags")
                        val selected = booleanArrayOf(flags and 1 != 0, flags and 2 != 0)
                        val size = android.text.format.Formatter.formatShortFileSize(this, data.getLong("size"))
                        panelDialog(this,look).setTitle("Журнал · $size")
                            .setMultiChoiceItems(arrayOf("Подробно", "Имена файлов и адреса запросов в подробном журнале"), selected) { _, i, on -> selected[i] = on }
                            .setPositiveButton("Применить") { _, _ ->
                                player.journal((if (selected[0]) 1 else 0) + (if (selected[1]) 2 else 0))
                            }
                            .setNeutralButton("Сохранить и поделиться") { _, _ ->
                                val file = Intent(Intent.ACTION_CREATE_DOCUMENT).setType("text/plain")
                                    .addCategory(Intent.CATEGORY_OPENABLE).putExtra(Intent.EXTRA_TITLE, "journal.txt")
                                try { startActivityForResult(file, 6) }
                                catch (_: ActivityNotFoundException) {
                                    Toast.makeText(this, "Нет приложения для выбора файла", Toast.LENGTH_LONG).show()
                                }
                            }.setNegativeButton("Отмена", null).show()
                    }
                }
                option("О программе…", "версия лицензии исходники GPL", symbol=R.drawable.panel_badge) { about() }
                if (player.updates != null) option("Обновления…", "проверять автоматически проверка версия выпуски GitHub", symbol=R.drawable.panel_update) {
                    showUpdates()
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // До первой выдачи библиотеки выбор хранится только в настройках.
        restore = savedInstanceState?.takeIf { it.containsKey("queue") }
        askingMusic = savedInstanceState?.getBoolean("askingMusic") == true
        openAudio = if (savedInstanceState == null) intent.takeIf { it.action == Intent.ACTION_VIEW }?.data
            else savedInstanceState.getString("openAudio")?.let(android.net.Uri::parse)
        journalUri = savedInstanceState?.getString("journalUri")?.let(android.net.Uri::parse)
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
        sort=glyph(tabs,R.drawable.panel_chevron,"Порядок") { sortMenu() }.apply { rotation=90f }
        direction=glyph(tabs,R.drawable.panel_arrow_up,"В обратном порядке") {
            val player=service ?: return@glyph
            val list=if (adding) -1 else listIndex
            val current=if (list>=0) player.listSort else player.librarySort
            player.collection("sort",list,if (current.startsWith("-")) 0 else 1,current.removePrefix("-"))
        }
        lists=button(tabs,"Библиотека") { sortMenu() }.apply {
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
        library=glyph(views,R.drawable.panel_grid,"Сетка",true) { setView(false,false) }
        layout=glyph(views,R.drawable.panel_album,"Прослушивание",true) { setView(true,false) }
        views.select(0)
        tabs.addView(views,if (narrow) 70.dp else 82.dp,38.dp)
        search=glyph(tabs,R.drawable.panel_search,"Поиск") {
            if (expanded || showingQueue || listIndex>=0) show()
            searchMode(!searching)
        }
        queue=glyph(tabs,R.drawable.panel_playlist,"Очередь, избранное и плейлисты") { openDrawer() }
        modes=glyph(tabs,R.drawable.panel_settings,"Настройки") { modeMenu() }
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
            text="Библиотека"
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
        manage = button(tools, "Действия") { if (adding) show(list = listIndex) else manageList() }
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
                panelDialog(this@MainActivity,look).setTitle("Ошибки чтения")
                    .setAdapter(ArrayAdapter(context, android.R.layout.simple_list_item_1, messages), null)
                    .setPositiveButton("Закрыть", null).show()
            }
        }
        root.addView(errors)
        updateNotice = Button(this).apply {
            visibility = View.GONE
            isAllCaps = false
            setOnClickListener { service?.updateAction("closed"); showUpdates() }
        }
        root.addView(updateNotice)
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
            setPadding(8.dp,7.dp,8.dp,8.dp)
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
                        Toast.makeText(this@MainActivity, "Трек в списке", Toast.LENGTH_SHORT).show()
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
            contentDescription = "Обложка крупно"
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
            contentDescription = "Сейчас играет"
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
            text = "Загрузка библиотеки…"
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
        heart=glyph(status,R.drawable.panel_heart,"В избранное") {
            val favorites=playlists.firstOrNull()?.tracks ?: return@glyph
            if (selected in 0 until available) service?.collection(if (selected in favorites) "remove" else "add",0,selected)
        }
        glyph(status,R.drawable.panel_volume,"Громкость") {
            getSystemService(android.media.AudioManager::class.java).adjustStreamVolume(
                android.media.AudioManager.STREAM_MUSIC,android.media.AudioManager.ADJUST_SAME,android.media.AudioManager.FLAG_SHOW_UI)
        }
        seek = object : Wave(this) {
            override fun onInitializeAccessibilityNodeInfo(info: AccessibilityNodeInfo) {
                super.onInitializeAccessibilityNodeInfo(info)
                val time = "${clock(progress / 1000)} из ${clock(max / 1000)}"
                if (Build.VERSION.SDK_INT >= 30) {
                    info.contentDescription = "Позиция"
                    info.stateDescription = time
                } else info.contentDescription = "Позиция, $time"
            }
        }.apply {
            setOnSeekBarChangeListener(seekEvents)
        }
        deck.addView(FrameLayout(this).apply {
            addView(seek, -1, -1)
            addView(seek.strip, FrameLayout.LayoutParams(-1, -1, Gravity.CENTER_VERTICAL))
        }, -1, 25.dp)
        deck.addView(status,-1,56.dp)
        val controls=LinearLayout(this).apply {
            gravity=Gravity.CENTER
        }
        shuffle=glyph(controls,R.drawable.panel_shuffle,"Вперемешку",true) { service?.send(Action.SHUFFLE) }
        previous=glyph(controls,R.drawable.panel_skip_previous,"Предыдущий трек",true) { service?.send(Action.PREVIOUS) }
        play=glyph(controls,R.drawable.panel_play,"Играть",true) {
            service?.send(if (service?.state?.playing == true) Action.PAUSE else Action.PLAY)
        }
        next=glyph(controls,R.drawable.panel_skip_next,"Следующий трек",true) { service?.send(Action.NEXT) }
        repeat=glyph(controls,R.drawable.panel_repeat,"Без повтора",true) {
            service?.send(when (service?.state?.repeat) {
                0 -> Action.REPEAT_ALL
                1 -> Action.REPEAT_ONE
                else -> Action.REPEAT_OFF
            })
        }
        deck.addView(controls,-1,56.dp)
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
        elapsed.contentDescription = "${elapsed.text}. Сменить формат времени"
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
            line("Нет доступа к Music", true)
            line("Разреши доступ к музыке, чтобы вернуть библиотеку. Плейлисты и статистика сохранены.")
        } else {
            line("ПЕРЕЛИВ")
            line("Плеер для музыки из своих файлов. Здесь есть библиотека, плейлисты, избранное и темы.",true)
            line("Удерживай трек, чтобы открыть меню. Настройки — шестерёнка вверху справа.")
        }
        if (Build.VERSION.SDK_INT>=33) {
            line("Доступ к музыке и аудио нужен для поиска и воспроизведения треков из папки Music.",true)
            line("Фото и видео — для обложек из папок альбомов. Можно отказать.")
            line("Уведомления — для сезонных напоминаний. Их можно разрешить позже.")
        } else line("Чтобы открыть музыку из папки Music, разреши доступ к файлам и медиа.",true)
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
        action("Демо без звука",false) { service?.openLibrary(demo=true) }
        action("Открыть Music",true) { requestMusic() }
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
            else panelDialog(this,look).setMessage("Уведомления отключены в настройках Android")
                .setPositiveButton("Настройки") { _, _ -> notificationSettings() }
                .setNegativeButton("Закрыть", null).show()
            return
        }
        val missing = when (code) {
            3 -> !granted(audioPermission)
            6 -> photoAccess() == PhotoAccess.NONE
            else -> return
        }
        if (missing) {
            val message = if (code == 3) "Нет доступа к музыке" else "Доступны только встроенные обложки"
            panelDialog(this,look).setMessage(message)
                .setPositiveButton("Настройки") { _, _ ->
                    startActivity(Intent(android.provider.Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        android.net.Uri.parse("package:$packageName")))
                }.setNegativeButton("Закрыть", null).show()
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
        playerMessage("Служба воспроизведения остановлена")
        elapsed.text = ""
    }

    private var offered: JSONObject? = null

    override fun refresh() {
        val player = service ?: return
        if (player.needsWelcome) return welcome()
        transferIfReady()
        val plan = player.recovery
        if (plan != null && plan !== offered) {
            offered = plan
            playerMessage("Запись прервалась. Копия сохранена")
            val path = plan.getJSONObject("edit").getString("path")
            val reason = plan.optString("recoveryError")
            panelDialog(this,look).setTitle("Завершить запись файла?")
                .setMessage(if (reason.isEmpty()) path else "$reason\n\n$path")
                .setPositiveButton("Продолжить") { _, _ ->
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
                }.setNegativeButton("Позже") { _, _ -> player.postponeRecovery() }
                .setOnCancelListener { player.postponeRecovery() }.show()
        }
        if (errors.tag !== player.readErrors) {
            errors.tag = player.readErrors
            errors.visibility = if (player.readErrors.isEmpty()) View.GONE else View.VISIBLE
            errors.text = "Ошибки чтения · ${player.readErrors.size}"
        }
        player.error?.let {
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
                play.contentDescription="Играть"
                show(remember = false)
            }
            playerMessage(it)
            elapsed.text = ""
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
                    source.text = playlists[listIndex].name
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
            shuffle.contentDescription = if (state.shuffled) "Вперемешку включено" else "Вперемешку"
        }
        if (repeat.tag != state.repeat) {
            repeat.tag = state.repeat
            repeat.symbol=if (state.repeat==2) R.drawable.panel_repeat_one else R.drawable.panel_repeat
            repeat.isActivated=state.repeat!=0
            repeat.setTextColor(if (state.repeat == 0) labelColor else accent)
            repeat.contentDescription = when (state.repeat) {
                1 -> "Повторять все"
                2 -> "Повторять один"
                else -> "Без повтора"
            }
        }
        if (libraryChanged || changed || displayedSource != state.source || displayedSeconds < 0) {
            val item = items[selected]
            label.maxLines=1
            label.setTypeface(android.graphics.Typeface.DEFAULT,android.graphics.Typeface.BOLD)
            label.text=item.title
            subtitle.text=listOf(item.artist,player.currentAlbum).filter { it.isNotBlank() }.joinToString(" · ")
            subtitle.visibility=if (subtitle.text.isEmpty()) View.GONE else View.VISIBLE
            displayedSource = state.source
        }
        val lastSecond = displayedSeconds
        displayTime(state)
        val caption = if (state.playing) "Пауза" else "Играть"
        if (play.contentDescription!=caption) {
            play.contentDescription=caption
            play.symbol=if (state.playing) R.drawable.panel_pause else R.drawable.panel_play
        }
        val ordering=if (listIndex<0 || adding) player.librarySort else player.listSort
        updateHeading(ordering)
        direction.symbol=if (ordering.startsWith("-"))
            R.drawable.panel_arrow_down else R.drawable.panel_arrow_up
        if (changed || libraryChanged || heart.tag!==playlists.firstOrNull()) {
            val favorites=playlists.firstOrNull()
            heart.tag=favorites
            val liked=favorites!=null && selected in favorites.tracks
            heart.symbol=if (liked) R.drawable.panel_heart_full else R.drawable.panel_heart
            heart.contentDescription=if (liked) "Убрать из избранного" else "В избранное"
            heart.isEnabled=selected in 0 until available
        }
        design?.playback(items.getOrNull(selected),small.drawable,state)
        updatePlaying?.invoke(state)
        if (!dragging) {
            seek.max = state.duration.toInt()
            seek.position(state.position.toInt(),state.level,changed || lastSecond != displayedSeconds)
        }
    }
}
