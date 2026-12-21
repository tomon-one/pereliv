package ru.pereliv.blik

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Rect
import android.graphics.PixelFormat
import android.graphics.PorterDuff
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.graphics.LinearGradient
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Shader
import android.os.SystemClock
import android.widget.SeekBar
import kotlin.math.sin
import kotlin.math.cos
import kotlin.math.exp

// Жесты, клавиши и TalkBack обрабатывает SeekBar. Кадры запрашивает только видимая полоса.
internal open class Wave(context: Context) : SeekBar(context), SurfaceHolder.Callback {
    private val dp = resources.displayMetrics.density
    private val line = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = 2 * dp
        strokeCap = Paint.Cap.ROUND
    }
    private val path = Path()
    private var gradient: Shader? = null
    private val transform = Matrix()
    private var tail: Shader? = null
    private var lastWidth = -1f
    private var colors = intArrayOf(0xff6fa8dc.toInt(),0xff8b7cf6.toInt())
    private var scene: Bitmap? = null
    private val item = Rect(768,0,896,128)
    private val bounds = Rect()
    private val brush = Paint(Paint.FILTER_BITMAP_FLAG)
    fun palette(next: IntArray, decoration: Bitmap?) {
        if (scene !== decoration) {
            scene = decoration
            strip.requestLayout()
            setPadding(paddingLeft,0,((if (scene == null) 10 else 52)*dp).toInt(),0)
            invalidate()
        }
        if (next.contentEquals(colors)) return
        colors = next
        updateGradient()
        invalidate()
    }
    private var visible = false
    private var scheduled = false
    private var surface: SurfaceHolder? = null
    // У полосы свой небольшой буфер. Касания, фокус и TalkBack остаются у SeekBar.
    val strip: SurfaceView = object : SurfaceView(context) {
        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val height = MeasureSpec.getSize(heightMeasureSpec)
            // Полная высота нужна только сезонному значку. Для волны хватает высоты бегунка с запасом.
            setMeasuredDimension(MeasureSpec.getSize(widthMeasureSpec),
                if (scene == null) minOf(height, (12 * dp).toInt()) else height)
        }
    }.apply {
        setZOrderOnTop(true)
        holder.setFormat(PixelFormat.TRANSLUCENT)
        holder.addCallback(this@Wave)
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }

    override fun surfaceCreated(holder: SurfaceHolder) {}
    override fun surfaceChanged(holder: SurfaceHolder, format: Int, w: Int, h: Int) {
        surface = holder
        invalidate()
    }
    override fun surfaceDestroyed(holder: SurfaceHolder) {
        surface = null
        stopFrames()
    }

    private val frame = Runnable {
        scheduled = false
        if (visible && !drawStrip()) invalidate()
    }

    private fun drawStrip(): Boolean {
        val holder = surface ?: return false
        val canvas = holder.lockCanvas() ?: return false
        try {
            canvas.drawColor(0, PorterDuff.Mode.CLEAR)
            drawWave(canvas)
        } finally {
            holder.unlockCanvasAndPost(canvas)
        }
        return true
    }
    private fun stopFrames() {
        if (scheduled) removeCallbacks(frame)
        scheduled = false
    }
    private var reference=0L
    private var positionMs = 0
    private var lastFrame=0L
    private var amplitude=0f
    var marker:PlayingMark?=null
    var onCoverFrame:((Float,Float)->Unit)?=null
    private var beat=0f
    private var hit=0f
    private var peak=.05f
    fun position(ms: Int, level: Float, clockChanged: Boolean) {
        positionMs = ms
        if (!visible) return
        val now=SystemClock.uptimeMillis()
        peak=maxOf(.02f,level,peak*exp(-((now-reference).coerceIn(0,4000))/4000f))
        val n=((level/peak-.45f)/.55f).coerceIn(0f,1f)
        hit=n*n
        reference=now
        // Системный ползунок обновляем вместе со счётчиком. Волна получает все отсчёты.
        if (progress == ms || (running && scheduled && !clockChanged && !isFocused && !isAccessibilityFocused)) return
        progress = ms
        if (!scheduled) invalidate()
    }

    fun userPosition(ms: Int) {
        positionMs = ms
        reference = 0
        invalidate()
    }
    fun suspendFrames() {
        amplitude=0f
        running=false
        lastFrame=0L
        stopFrames()
    }
    var running = false
        set(value) {
            if (field == value) return
            field = value
            lastFrame=SystemClock.uptimeMillis()
            reference=0
            invalidate()
        }

    init {
        thumb = null
        progressDrawable = null
        setPadding((10 * dp).toInt(), 0, (10 * dp).toInt(), 0)
    }

    override fun onVisibilityAggregated(isVisible: Boolean) {
        super.onVisibilityAggregated(isVisible)
        visible = isVisible
        if (isVisible) {
            progress = positionMs
            invalidate()
        } else {
            lastFrame = 0L
            stopFrames()
        }
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        updateGradient()
    }
    private fun updateGradient() {
        lastWidth = -1f
        gradient = LinearGradient(0f,0f,1f,0f,colors,null,Shader.TileMode.CLAMP)
        tail = LinearGradient(0f,0f,1f,0f,colors.last(),colors.last() and 0xffffff,Shader.TileMode.CLAMP)
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (scene != null && event.actionMasked == MotionEvent.ACTION_DOWN && event.x > width-42*dp) return false
        if (event.actionMasked == MotionEvent.ACTION_DOWN) progress = positionMs
        return super.onTouchEvent(event)
    }

    override fun onDraw(canvas: Canvas) {
        if (surface == null) drawWave(canvas)
        else if (!scheduled && visible) scheduled = post(frame)
    }

    private fun drawWave(canvas: Canvas) {
        val span = (width - paddingLeft - paddingRight).coerceAtLeast(0).toFloat()
        val now=SystemClock.uptimeMillis()
        val dt=(now-lastFrame).coerceIn(0,200)/1000f
        lastFrame=now
        amplitude=(amplitude+if (running) 2*dt else -2*dt).coerceIn(0f,1f)
        beat+=(hit-beat)*(1-exp(-dt/if (hit>beat) .12f else .5f))
        val extra=if (running && reference>0 && !isPressed) (now-reference).coerceIn(0,240) else 0
        val end = span * minOf(max.toLong(),positionMs+extra) / max.coerceAtLeast(1)
        val mid = (if (surface == null) height else canvas.height) * .5f
        val phase = if ((running || amplitude>0) && visible) now % 3800 * (2 * Math.PI / 3800) else 0.0
        marker?.pulse(beat,now,running)
        // У большой волны и свечения общий кадр и замер баса с полосой времени.
        onCoverFrame?.invoke((.5-.5*cos((now%8000)*Math.PI/4000)).toFloat(),beat*amplitude)
        scene?.let {
            val x = width-21*dp
            val r = minOf(mid-2*dp,18*dp)
            bounds.set((x-r).toInt(),(mid-r).toInt(),(x+r).toInt(),(mid+r).toInt())
            canvas.save()
            canvas.rotate(6*sin(phase).toFloat(),x,mid)
            canvas.drawBitmap(it,item,bounds,brush)
            canvas.restore()
        }
        canvas.save()
        canvas.translate(paddingLeft.toFloat(), mid)
        line.shader = null
        line.color = 0xff39485a.toInt()
        canvas.drawLine(0f, 0f, span, 0f, line)
        val fade = minOf(end/2, 8*dp)
        if (end > 0 && end != lastWidth) {
            lastWidth = end
            transform.setScale(end-fade,1f)
            gradient?.setLocalMatrix(transform)
            transform.setScale(fade,1f)
            transform.postTranslate(end-fade,0f)
            tail?.setLocalMatrix(transform)
        }
        path.rewind()
        if ((running || amplitude>0) && visible) {
            val ripple = now % 4700 * (2 * Math.PI / 4700)
            val h=amplitude*amplitude*(3-2*amplitude)*(.9f+.55f*beat)*dp
            val a=Math.PI/16/dp
            val b=Math.PI/26/dp
            fun y(x: Float)=h*(sin(a*x-phase)+.24*sin(b*x-ripple)).toFloat()
            fun slope(x: Float)=h*(a*cos(a*x-phase)+.24*b*cos(b*x-ripple)).toFloat()
            var x=0f
            var point=y(x)
            var tangent=slope(x)
            path.moveTo(x,point)
            while (x<end) {
                val next=minOf(end,x+8*dp)
                val width=(next-x)/3
                val target=y(next)
                val out=slope(next)
                path.cubicTo(x+width,point+width*tangent,next-width,target-width*out,next,target)
                x=next
                point=target
                tangent=out
            }
            if (!scheduled) scheduled=postDelayed(frame,52)
        } else {
            path.moveTo(0f,0f)
            path.lineTo(end,0f)
        }
        if (end>0) {
            canvas.save()
            canvas.clipRect(0f,-mid,end-fade,mid)
            line.shader = gradient
            canvas.drawPath(path,line)
            canvas.restore()
            canvas.save()
            canvas.clipRect(end-fade,-mid,end,mid)
            line.shader = tail
            canvas.drawPath(path,line)
            canvas.restore()
        }
        if (isPressed || isFocused) {
            line.shader = null
            line.color = colors.last()
            canvas.drawCircle(end,0f,5*dp,line)
        }
        canvas.restore()
    }
}

// RunWave из 0.1.1. Форма зависит только от ширины, на кадре меняется высота гребней.
internal class CoverWave(context:Context, private val colors:IntArray):View(context) {
    private val dp=resources.displayMetrics.density
    private val paint=Paint(Paint.ANTI_ALIAS_FLAG).apply {
        strokeCap=Paint.Cap.ROUND
        strokeWidth=3*dp
        style=Paint.Style.STROKE
    }
    private val path=Path()
    private var shape=FloatArray(0)
    private var level=0f

    override fun onSizeChanged(w:Int,h:Int,oldw:Int,oldh:Int) {
        if (w<=0) return
        paint.shader=LinearGradient(0f,0f,w.toFloat(),0f,colors,null,Shader.TileMode.CLAMP)
        shape=FloatArray((w/(3*dp)).toInt()+1) { i ->
            val x=i*3*dp
            sin(x/(22*dp))*sin(Math.PI*x/w).toFloat()
        }
    }

    fun pulse(value:Float) {
        if (value==level) return
        level=value
        invalidate()
    }

    override fun onDraw(canvas:Canvas) {
        val mid=height*.5f
        val amplitude=height*(.07f+.41f*level)
        path.rewind()
        path.moveTo(0f,mid)
        for (i in 1 until shape.size) path.lineTo(i*3*dp,mid+shape[i]*amplitude)
        path.lineTo(width.toFloat(),mid)
        canvas.drawPath(path,paint)
    }
}

// Рамка и индикатор только у текущей плитки. Общий такт с волной, без отдельного таймера.
internal class PlayingMark(private val dp:Float,private val colors:IntArray):android.graphics.drawable.Drawable() {
    private val paint=Paint(Paint.ANTI_ALIAS_FLAG).apply { strokeCap=Paint.Cap.ROUND }
    private var edge:Shader?=null
    private val panel=LinearGradient(8*dp,0f,34*dp,0f,colors,null,Shader.TileMode.CLAMP)
    private val bars = FloatArray(5) { height(it, 0f, 0f) }
    private var silent = true
    private fun height(i: Int, level: Float, phase: Float) =
        (1.4f + (2 - kotlin.math.abs(i - 2)) * 1.3f) * (.8f + level * (.5f + .35f * sin(phase - i))) * dp
    override fun onBoundsChange(bounds:Rect) {
        edge=LinearGradient(0f,0f,bounds.width().coerceAtLeast(1).toFloat(),0f,colors,null,Shader.TileMode.CLAMP)
    }
    fun pulse(value:Float,now:Long,active:Boolean) {
        if (!isVisible || callback==null) return
        val next=if (active && value>.01f) value else 0f
        if (next == 0f && silent) return
        silent = next == 0f
        val phase = (now % 62832) * .004f
        // Перерисовка индикатора затрагивает всё окно. Пропускаем субпиксельные изменения.
        if (!silent && bars.indices.all { kotlin.math.abs(height(it, next, phase) - bars[it]) < 1f }) return
        for (i in bars.indices) bars[i] = height(i, next, phase)
        invalidateSelf()
    }
    override fun draw(canvas:Canvas) {
        paint.style=Paint.Style.STROKE
        paint.strokeWidth=3*dp
        paint.shader=edge
        canvas.drawRoundRect(1.5f*dp,1.5f*dp,bounds.width()-1.5f*dp,bounds.height()-1.5f*dp,7*dp,7*dp,paint)
        paint.style=Paint.Style.FILL
        paint.shader=panel
        val y=bounds.height()-21*dp
        canvas.drawRoundRect(8*dp,y-13*dp,34*dp,y+13*dp,8*dp,8*dp,paint)
        paint.shader=null
        paint.strokeWidth=1.3f*dp
        paint.color=if (android.graphics.Color.luminance(colors.first())>.18f) 0xff141518.toInt() else android.graphics.Color.WHITE
        repeat(5) { i ->
            val x=(21f+(i-2)*16f/6)*dp
            val h=bars[i]
            canvas.drawLine(x,y-h,x,y+h,paint)
        }
    }
    override fun setAlpha(alpha:Int) { paint.alpha=alpha }
    override fun setColorFilter(filter:android.graphics.ColorFilter?) { paint.colorFilter=filter }
    @Deprecated("Deprecated in Android")
    override fun getOpacity()=android.graphics.PixelFormat.TRANSLUCENT
}
