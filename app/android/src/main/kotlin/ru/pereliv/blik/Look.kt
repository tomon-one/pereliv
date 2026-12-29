package ru.pereliv.blik

import android.animation.ValueAnimator
import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.res.ColorStateList
import android.content.res.Configuration
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.graphics.drawable.LayerDrawable
import android.graphics.drawable.StateListDrawable
import android.graphics.ColorFilter
import android.graphics.PixelFormat
import android.graphics.Typeface
import android.graphics.Color
import android.graphics.Path
import android.graphics.drawable.GradientDrawable
import android.graphics.drawable.GradientDrawable.Orientation
import android.view.View
import android.view.Gravity
import android.view.MotionEvent
import android.view.ViewGroup
import android.widget.*
import org.json.JSONArray
import org.json.JSONObject

private val directions = listOf("up","down","right","left","rise","fall","round")
private val orientations = arrayOf(Orientation.BOTTOM_TOP,Orientation.TOP_BOTTOM,Orientation.LEFT_RIGHT,
    Orientation.RIGHT_LEFT,Orientation.BL_TR,Orientation.TL_BR,Orientation.TOP_BOTTOM)

private fun JSONArray.colors() = IntArray(maxOf(length(),2)) { getLong(it.coerceAtMost(length()-1)).toInt() }
// Один раз при смене палитры рисуем маленькие образцы в их экранном размере.
private fun Drawable.raster(context:Context,w:Int,h:Int):Drawable {
    val bitmap=Bitmap.createBitmap(w,h,Bitmap.Config.ARGB_8888)
    setBounds(0,0,w,h)
    draw(Canvas(bitmap))
    bitmap.prepareToDraw()
    return BitmapDrawable(context.resources,bitmap).apply { setBounds(0,0,w,h) }
}

private fun gradient(line: IntArray, slope: Int) = GradientDrawable(orientations[slope],line).apply {
    if (slope == 6) gradientType = GradientDrawable.RADIAL_GRADIENT
}

// CoverGlow из 0.1.1 в половинном разрешении. Считаем один раз в потоке обложек.
internal fun coverGlow(source:Bitmap):Pair<Bitmap,Int> {
    val small=Bitmap.createScaledBitmap(source,32,32,true)
    val pixels=IntArray(32*32)
    small.getPixels(pixels,0,32,0,0,32,32)
    var red=0L
    var green=0L
    var blue=0L
    var total=0L
    for (pixel in pixels) {
        val r=Color.red(pixel)
        val g=Color.green(pixel)
        val b=Color.blue(pixel)
        val weight=(maxOf(r,g,b)-minOf(r,g,b)+5)*Color.alpha(pixel)
        red+=r*weight
        green+=g*weight
        blue+=b*weight
        total+=weight
    }
    val tint=if (total==0L) Color.GRAY else Color.rgb((red/total).toInt(),(green/total).toInt(),(blue/total).toInt())

    // Два прохода с прозрачными краями. Сумма весов симметричного ядра равна 255.
    val weights=intArrayOf(29,28,25,20,15,11,7,4,2,1)
    val paint=Paint().apply {
        xfermode=android.graphics.PorterDuffXfermode(android.graphics.PorterDuff.Mode.ADD)
    }
    fun blur(input:Bitmap,horizontal:Boolean):Bitmap {
        // По краям оставляем прозрачный пиксель для плавного увеличения ореола.
        val output=Bitmap.createBitmap(52,52,Bitmap.Config.ARGB_8888)
        val canvas=Canvas(output)
        for (i in -weights.lastIndex..weights.lastIndex) {
            paint.alpha=weights[kotlin.math.abs(i)]
            val x=if (horizontal) 10f+i else 0f
            val y=if (horizontal) 10f else i.toFloat()
            canvas.drawBitmap(input,x,y,paint)
        }
        return output
    }
    return blur(blur(small,true),false) to tint
}

// NoCover из 0.1.1. Не выделяем растровое изображение для каждой пустой плитки.
internal class NoCover(private val title: String, dark: Boolean) : Drawable() {
    private val letter = initial.find(title)?.value?.uppercase() ?: "♪"
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        textAlign = Paint.Align.CENTER
        typeface = Typeface.DEFAULT_BOLD
    }
    private var background = 0

    init { recolor(dark) }

    fun recolor(dark: Boolean) {
        var hash = 0x811c9dc5u
        for (c in title.lowercase()) hash = (hash xor c.code.toUInt()) * 0x01000193u
        val light = if (dark) .32f else .62f
        val value = light + .45f * minOf(light, 1-light)
        background = Color.HSVToColor(floatArrayOf((hash % 360u).toFloat(), 2*(1-light/value), value))
        invalidateSelf()
    }

    override fun draw(canvas: Canvas) {
        val x = bounds.exactCenterX()
        val y = bounds.exactCenterY()
        val side = minOf(bounds.width(), bounds.height()).toFloat()
        val half = side/2
        val radius = side.coerceAtMost(128f)*.1f
        paint.color = background
        canvas.drawRoundRect(x-half,y-half,x+half,y+half,radius,radius,paint)
        paint.color = 0xe6ffffff.toInt()
        paint.textSize = side*.42f
        canvas.drawText(letter,x,y-(paint.ascent()+paint.descent())/2,paint)
    }

    override fun setAlpha(alpha: Int) { paint.alpha=alpha }
    override fun setColorFilter(filter: ColorFilter?) { paint.colorFilter=filter }
    @Deprecated("Deprecated in Java")
    override fun getOpacity() = PixelFormat.TRANSLUCENT

    companion object {
        private val initial = Regex("""[\p{L}\p{N}]\p{M}*""")
    }
}

internal class GlyphButton(context: Context, icon: Int, val disc: Boolean = false) : Button(context,null,0) {
    private val dp = resources.displayMetrics.density
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private var foreground = 0xffebebee.toInt()
    private var panel = 0xff111e2a.toInt()
    private var accent = 0xff6fa8dc.toInt()
    private var motion = true
    private var image = requireNotNull(context.getDrawable(icon)).mutate()
    var large=false
    private var fraction=1f
    private var action:ValueAnimator?=null
    private var old:Drawable?=null
    private var path:Path?=null
    var symbol = icon
        set(value) {
            if (value==field) return
            val before=image
            field=value
            image=requireNotNull(context.getDrawable(value)).mutate()
            if (isShown && isLaidOut && motion && !isInLayout) {
                if (action?.isRunning!=true) kick()
                old=before
            }
            invalidate()
        }

    init {
        isFocusable=true
        isClickable=true
    }

    fun palette(look: Look) {
        foreground=look.text
        panel=look.panel
        accent=look.line.first()
        motion=look.motion
        if (!motion) finish()
        invalidate()
    }

    private fun kick() {
        if (!motion || !isEnabled || !isShown) return
        val animator=action ?: ValueAnimator.ofFloat(0f,1f).apply {
            duration=420
            interpolator=android.view.animation.LinearInterpolator()
            addUpdateListener {
                fraction=it.animatedFraction
                if (fraction>=1f) old=null
                invalidate()
            }
        }.also { action=it }
        old=null
        animator.start()
    }

    private fun finish() {
        action?.cancel()
        fraction=1f
        old=null
    }

    override fun onDetachedFromWindow() {
        finish()
        super.onDetachedFromWindow()
    }

    override fun setPressed(pressed:Boolean) {
        if (pressed!=isPressed) invalidate()
        super.setPressed(pressed)
    }

    override fun performClick(): Boolean {
        kick()
        return super.performClick()
    }

    // Координаты SVG 24×24. Двигаются детали значка, фон и область нажатия стоят на месте.
    private fun move(canvas:Canvas, color:Int) {
        val t=fraction
        val k=t*t*(3-2*t)
        fun pulse(offset:Float=0f,span:Float=1f)=
            kotlin.math.sin(Math.PI*((t-offset)/span).coerceIn(0f,1f)).toFloat()
        fun part(l:Float,top:Float,r:Float,bottom:Float,dx:Float=0f,dy:Float=0f,s:Float=1f) {
            canvas.save()
            canvas.translate(dx,dy)
            canvas.scale(s,s,(l+r)/2,(top+bottom)/2)
            canvas.clipRect(l,top,r,bottom)
            image.draw(canvas)
            canvas.restore()
        }
        when (symbol) {
            R.drawable.panel_grid -> {
                part(0f,0f,12f,12f,s=1-.30f*pulse(0f,.55f))
                part(12f,0f,24f,12f,s=1-.30f*pulse(.15f,.55f))
                part(12f,12f,24f,24f,s=1-.30f*pulse(.30f,.55f))
                part(0f,12f,12f,24f,s=1-.30f*pulse(.45f,.55f))
                return
            }
            R.drawable.panel_playlist -> {
                for (i in 0..2) part(0f,3.5f+i*5,if (i==2) 12f else 17f,8.5f+i*5,2.4f*pulse(i*.12f,.6f))
                val y=-2.5f*pulse(.2f,.8f)
                part(17f,0f,24f,13.5f,dy=y)
                part(12f,13.5f,24f,24f,dy=y)
                return
            }
            R.drawable.panel_skip_next, R.drawable.panel_skip_previous -> {
                val forward=symbol==R.drawable.panel_skip_next
                val dx=if (forward) 1f else -1f
                val cut=if (forward) 16.5f else 7.5f
                part(if (forward) 0f else cut,0f,if (forward) cut else 24f,24f,dx*2.7f*pulse(),s=1-.05f*pulse())
                part(if (forward) cut else 0f,0f,if (forward) 24f else cut,24f,dx*1.2f*pulse(.15f,.85f))
                return
            }
            R.drawable.panel_search -> {
                val angle=2*Math.PI*k
                canvas.translate(1.6f*kotlin.math.sin(angle).toFloat(),1.6f*(kotlin.math.cos(angle).toFloat()-1))
            }
            R.drawable.panel_album -> canvas.rotate(360*k,12f,12f)
            R.drawable.panel_settings -> canvas.rotate(60*k,12f,12f)
            R.drawable.panel_close -> canvas.rotate(90*k,12f,12f)
            R.drawable.panel_back -> canvas.translate(-3*pulse(),0f)
            R.drawable.panel_repeat, R.drawable.panel_repeat_one -> canvas.rotate(180*(k-1),12f,12f)
            R.drawable.panel_arrow_down, R.drawable.panel_arrow_up -> canvas.rotate(180*(k-1),12f,12f)
            R.drawable.panel_chevron -> canvas.translate(3*pulse(),0f)
            R.drawable.panel_volume -> {
                part(0f,0f,11.6f,24f)
                part(11.6f,0f,24f,24f,dx=pulse(),s=1+.2f*pulse())
                return
            }
            R.drawable.panel_shuffle -> {
                image.draw(canvas)
                paint.color=color
                paint.alpha=image.alpha
                val y=5*kotlin.math.cos(Math.PI*k).toFloat()
                canvas.drawCircle(3+17*k,12-y,1.9f,paint)
                canvas.drawCircle(3+17*k,12+y,1.9f,paint)
                return
            }
            R.drawable.panel_heart,R.drawable.panel_heart_full -> {
                val grow=1+.23f*pulse(0f,.7f)
                canvas.scale(grow,grow,12f,12f)
                old?.let {
                    it.bounds=image.bounds
                    it.setTint(color)
                    it.alpha=image.alpha
                    val from=if (symbol==R.drawable.panel_heart_full) 24*(1-k) else 24*k
                    canvas.save()
                    canvas.clipRect(0f,0f,24f,from)
                    (if (symbol==R.drawable.panel_heart_full) it else image).draw(canvas)
                    canvas.restore()
                    canvas.clipRect(0f,from,24f,24f)
                    (if (symbol==R.drawable.panel_heart_full) image else it).draw(canvas)
                    return
                }
            }
            R.drawable.panel_play, R.drawable.panel_pause -> if (old!=null) {
                val v=if (symbol==R.drawable.panel_pause) k else 1-k
                val p=path ?: Path().also { path=it }
                p.rewind()
                p.moveTo(8-1.5f*v,5f)
                p.lineTo(13.5f-3*v,8.2f-3.2f*v)
                p.lineTo(13.5f-3*v,15.8f+3.2f*v)
                p.lineTo(8-1.5f*v,19f)
                p.close()
                p.moveTo(13.5f,8.2f-3.2f*v)
                p.lineTo(19-1.5f*v,12-7*v)
                p.lineTo(19-1.5f*v,12+7*v)
                p.lineTo(13.5f,15.8f+3.2f*v)
                p.close()
                paint.style=Paint.Style.FILL_AND_STROKE
                paint.strokeJoin=Paint.Join.ROUND
                paint.strokeWidth=1.6f
                paint.color=color
                canvas.drawPath(p,paint)
                paint.style=Paint.Style.FILL
                return
            }
            else -> canvas.scale(1+.2f*pulse(),1+.2f*pulse(),12f,12f)
        }
        image.draw(canvas)
    }

    override fun onDraw(canvas: Canvas) {
        val x=width/2f
        val y=height/2f
        paint.color=foreground
        if (disc) canvas.drawCircle(x,y,minOf((if (large) 34 else 26)*dp,x,y),paint)
        else if (isPressed || isFocused) {
            paint.alpha=34
            canvas.drawRoundRect(2*dp,2*dp,width-2*dp,height-2*dp,8*dp,8*dp,paint)
        }
        val half=((if (large) { if (disc) 17 else 13 } else if (disc) 13 else 10)*dp).toInt()
        val color=if (disc) panel else foreground
        image.setTint(color)
        image.alpha=when {
            !isEnabled -> 70
            isSelected || isActivated || disc -> 255
            else -> 178
        }
        if (fraction<1f) {
            canvas.save()
            canvas.translate(x-half,y-half)
            canvas.scale(half/12f,half/12f)
            image.setBounds(0,0,24,24)
            move(canvas,color)
            canvas.restore()
        } else {
            image.setBounds(x.toInt()-half,y.toInt()-half,x.toInt()+half,y.toInt()+half)
            image.draw(canvas)
        }
        if (!disc && parent !is SwitchStrip && (isActivated || isSelected)) {
            paint.color=accent
            canvas.drawRoundRect(x-7*dp,y+14*dp,x+7*dp,y+16*dp,dp,dp,paint)
        }
        if (text.endsWith("•")) {
            paint.color=accent
            canvas.drawCircle(x+9*dp,y-9*dp,3*dp,paint)
        }
    }
}

// Текст в строке остаётся неподвижным, реагирует только его значок.
private class PressIcon(source:Drawable,area:Rect=source.copyBounds()):android.graphics.drawable.DrawableWrapper(source) {
    private var scale=1f
    private var pressed=false
    private var animation:ValueAnimator?=null
    init { bounds=area }
    override fun isStateful()=true
    override fun onStateChange(state:IntArray):Boolean {
        val down=android.R.attr.state_pressed in state
        if (down && !pressed && ValueAnimator.areAnimatorsEnabled()) {
            val pulse=animation ?: ValueAnimator.ofFloat(1f,1.18f,1f).apply {
                duration=360
                addUpdateListener { scale=it.animatedValue as Float; invalidateSelf() }
            }.also { animation=it }
            pulse.start()
        }
        pressed=down
        return super.onStateChange(state)
    }
    override fun draw(canvas:Canvas) {
        if (scale==1f) return super.draw(canvas)
        canvas.save()
        canvas.scale(scale,scale,bounds.exactCenterX(),bounds.exactCenterY())
        super.draw(canvas)
        canvas.restore()
    }
}

internal fun TextView.settingIcon(id:Int) {
    val dp=resources.displayMetrics.density
    val side=(18*dp).toInt()
    textSize=14f
    gravity=Gravity.START or Gravity.CENTER_VERTICAL
    compoundDrawablePadding=(12*dp).toInt()
    val icon=requireNotNull(context.getDrawable(id)).mutate()
    icon.setBounds(0,0,side,side)
    setCompoundDrawables(icon,null,compoundDrawables[2],null)
}

// Заголовки и пояснения начинаются на одной линии за значком (18 + 12 dp).
internal fun LinearLayout.settingHint(value:String):TextView = TextView(context).also {
    val dp=resources.displayMetrics.density
    it.text=value
    it.textSize=12f
    it.alpha=.74f
    it.setPadding((30*dp).toInt(),0,0,(12*dp).toInt())
    addView(it)
}

// Сохраняем обработку жестов, клавиш и TalkBack системного SeekBar.
internal class SettingSlider(context:Context, withIcon:Boolean=true):SeekBar(context,null,0) {
    // Во время перехода рисуем между делениями, не меняя значение SeekBar.
    private var thumbPosition:Float?=null
    private var opacity=1f
    fun transition(position:Float, opacity:Float) {
        thumbPosition=position.takeUnless { it==progress.toFloat() }
        this.opacity=opacity
        invalidate()
    }
    private val dp=resources.displayMetrics.density
    private val brush=Paint(Paint.ANTI_ALIAS_FLAG)
    private var line=intArrayOf(Color.WHITE,Color.WHITE)
    private var ink=Color.WHITE
    init {
        isFocusable=true
        setPadding(((if (withIcon) 30 else 10)*dp).toInt(),0,(10*dp).toInt(),0)
        minHeight=(48*dp).toInt()
    }
    fun palette(look:Look) {
        ink=look.text
        line=look.line
        brush.shader=null
        invalidate()
    }
    override fun onSizeChanged(w:Int,h:Int,oldw:Int,oldh:Int) {
        super.onSizeChanged(w,h,oldw,oldh)
        brush.shader=null
    }
    override fun onDraw(canvas:Canvas) {
        val x=paddingLeft.toFloat()
        val end=width-paddingRight.toFloat()
        if (end<=x) return
        val y=height*.5f
        val at=kotlin.math.round(x+(end-x)*(thumbPosition ?: progress.toFloat())/max.coerceAtLeast(1))
        val fill=brush.shader ?: android.graphics.LinearGradient(x,y,end,y,line,null,android.graphics.Shader.TileMode.CLAMP)
        brush.shader=null
        brush.color=ink and 0xffffff or ((0x23*opacity).toInt() shl 24)
        val r=2*dp
        val radius=(if (isPressed) 8 else 7)*dp
        // Чтобы дорожка не просвечивала сквозь ручку, заводим концы только под её край.
        val gap=if (opacity<1f) radius-dp else 0f
        val start=if (gap>0) at+gap else x
        if (start<end) canvas.drawRoundRect(start,y-r,end,y+r,r,r,brush)
        if (isPressed || isFocused) canvas.drawCircle(at,y,12*dp,brush)
        brush.color=ink
        brush.shader=fill
        // Цветная часть сама уходит в ноль. Меняем прозрачность только у дорожки и ручки.
        if (at-gap>x) canvas.drawRoundRect(x,y-r,at-gap,y+r,r,r,brush)
        brush.shader=null
        brush.alpha=(Color.alpha(ink)*opacity).toInt()
        canvas.drawCircle(at,y,radius,brush)
        brush.shader=fill
    }
}

private fun tabCurve()=android.view.animation.PathInterpolator(.25f,.1f,.25f,1f)

// Общий список остаётся один. На время перехода храним команды отрисовки прежней вкладки.
internal class TabPages(context:Context):LinearLayout(context) {
    var swipe:(Int)->Unit={}
    private var outgoing:android.graphics.Picture?=null
    private var offset=0
    private var startX=0f
    private var startY=0f
    private val slop=android.view.ViewConfiguration.get(context).scaledTouchSlop
    private val slide=ValueAnimator.ofFloat(0f,1f).apply {
        duration=300
        interpolator=tabCurve()
        addUpdateListener {
            if (it.animatedFraction>=1f) outgoing=null
            invalidate()
        }
    }

    init { orientation=VERTICAL }

    fun slideFrom(direction:Int) {
        if (width==0 || height==0 || !isShown) return
        val picture=android.graphics.Picture()
        val canvas=picture.beginRecording(width,height)
        try { super.dispatchDraw(canvas) } finally { picture.endRecording() }
        slide.cancel()
        outgoing=picture
        offset=width*direction
        slide.start()
    }

    override fun dispatchDraw(canvas:Canvas) {
        val picture=outgoing ?: return super.dispatchDraw(canvas)
        val dx=(offset*slide.animatedFraction).toInt()
        canvas.save()
        canvas.translate(-dx.toFloat(),0f)
        canvas.drawPicture(picture)
        canvas.translate(offset.toFloat(),0f)
        super.dispatchDraw(canvas)
        canvas.restore()
    }

    override fun onInterceptTouchEvent(e:MotionEvent):Boolean {
        if (e.actionMasked==MotionEvent.ACTION_DOWN) {
            startX=e.x
            startY=e.y
        } else if (e.actionMasked==MotionEvent.ACTION_MOVE && e.pointerCount==1) {
            val dx=kotlin.math.abs(e.x-startX)
            return dx>slop && dx>kotlin.math.abs(e.y-startY)*1.5f
        }
        return false
    }

    override fun onTouchEvent(e:MotionEvent):Boolean {
        if (e.actionMasked==MotionEvent.ACTION_UP) {
            val dx=e.x-startX
            if (kotlin.math.abs(dx)>maxOf(3*slop,width/8) && kotlin.math.abs(dx)>kotlin.math.abs(e.y-startY))
                swipe(if (dx<0) 1 else -1)
        }
        return true
    }

    override fun onDetachedFromWindow() {
        slide.cancel()
        outgoing=null
        super.onDetachedFromWindow()
    }
}

internal class SwitchStrip(context:Context,private val sections:Boolean=false,private val pages:Boolean=false):LinearLayout(context) {
    private val dp=resources.displayMetrics.density
    private val paint=Paint(Paint.ANTI_ALIAS_FLAG)
    private var selectedTab=0
    private var edge=0f
    private var start=0f
    private var tint:android.graphics.LinearGradient?=null
    private var bg=0x12ffffff
    private var moving=true
    private val animation=ValueAnimator.ofFloat(0f,1f).apply {
        duration=if (pages) 300 else 210
        interpolator=if (pages) tabCurve() else android.view.animation.DecelerateInterpolator(1.6f)
        addUpdateListener {
            edge=start+(selectedTab-start)*it.animatedFraction
            invalidate()
        }
    }
    init {
        setWillNotDraw(false)
        gravity=Gravity.CENTER_VERTICAL
    }
    fun palette(look: Look) {
        moving=look.motion
        bg=if (look.dark) 0x15ffffff else 0x10000000
        val stops=look.line.map { (it and 0xffffff) or 0x4d000000 }.toIntArray()
        tint=android.graphics.LinearGradient(0f,0f,(if (sections) 112 else 42)*dp,0f,stops,null,
            android.graphics.Shader.TileMode.MIRROR)
        invalidate()
    }
    fun select(index:Int) {
        for (i in 0 until childCount) getChildAt(i).isSelected=i==index
        if (selectedTab==index) return
        animation.cancel()
        start=edge
        selectedTab=index
        if (moving && isShown && width>0) animation.start()
        else { edge=index.toFloat(); invalidate() }
    }
    override fun onDetachedFromWindow() {
        animation.cancel()
        edge=selectedTab.toFloat()
        super.onDetachedFromWindow()
    }
    override fun onDraw(canvas: Canvas) {
        if (childCount==0) return
        val i=edge.toInt().coerceIn(0,childCount-1)
        val a=getChildAt(i)
        val b=getChildAt(minOf(i+1,childCount-1))
        val x=a.left+(b.left-a.left)*(edge-i)
        val w=a.width+(b.width-a.width)*(edge-i)
        val pad=3*dp
        val radius=if (sections) 19*dp else 11*dp
        // Скругляем видимую часть полосы, не накладывая маску на все подписи и значки.
        val rail=parent as? HorizontalScrollView
        val left=rail?.scrollX?.toFloat() ?: 0f
        val right=minOf(width.toFloat(),left+(rail?.width ?: width))
        paint.color=bg
        canvas.drawRoundRect(left,0f,right,height.toFloat(),radius,radius,paint)
        val from=maxOf(left,x)+pad
        val to=minOf(right,x+w)-pad
        if (to<=from) return
        canvas.save()
        canvas.translate(x,0f)
        paint.color=Color.WHITE
        paint.shader=tint
        canvas.drawRoundRect(from-x,pad,to-x,height-pad,radius-pad,radius-pad,paint)
        paint.shader=null
        canvas.restore()
    }
}

internal fun Button.panelAction(theme:Look, primary:Boolean) {
    val dp=resources.displayMetrics.density
    fun px(n:Int)=(n*dp).toInt()
    isAllCaps=false
    stateListAnimator=null
    elevation=0f
    textSize=13f
    typeface=Typeface.DEFAULT_BOLD
    minWidth=0
    minimumWidth=0
    minHeight=px(48)
    backgroundTintList=null
    val ink=if (primary) theme.panel else theme.text
    setTextColor(ColorStateList(arrayOf(intArrayOf(-android.R.attr.state_enabled),intArrayOf()),
        intArrayOf(theme.secondary,ink)))
    fun tile(color:Int)=GradientDrawable().apply { cornerRadius=8*dp; setColor(color) }
    val fill=StateListDrawable().apply {
        addState(intArrayOf(-android.R.attr.state_enabled),tile(if (primary) theme.divider else Color.TRANSPARENT))
        addState(intArrayOf(),tile(if (primary) theme.text else Color.TRANSPARENT))
    }
    val ripple=android.graphics.drawable.RippleDrawable(ColorStateList.valueOf(theme.divider),fill,null)
    background=android.graphics.drawable.InsetDrawable(ripple,px(4),px(4),px(4),px(4))
    setPadding(px(12),px(6),px(12),px(6))
}

private fun CheckedTextView.panelCheck(theme:Look) {
    val dp=resources.displayMetrics.density
    val side=(20*dp).toInt()
    val box=GradientDrawable().apply {
        cornerRadius=6*dp
        setSize(side,side)
        setStroke((1.5f*dp).toInt(),theme.secondary)
    }
    val fill=gradient(theme.line,2).apply {
        cornerRadius=6*dp
        setSize(side,side)
    }
    val mark=requireNotNull(context.getDrawable(R.drawable.panel_check)).mutate()
    mark.setTint(theme.data.getLong("onRun").toInt())
    val checked=LayerDrawable(arrayOf(fill,mark)).apply {
        val inset=(2*dp).toInt()
        setLayerSize(1,side-2*inset,side-2*inset)
        setLayerInset(1,inset,inset,inset,inset)
    }
    checkMarkTintList=null
    checkMarkDrawable=null
    val indicator=StateListDrawable().apply {
        addState(intArrayOf(android.R.attr.state_checked),checked)
        addState(intArrayOf(),box)
        setBounds(0,0,side,side)
    }
    // В некоторых темах Android отметка задана как drawableStart.
    compoundDrawablePadding=(12*dp).toInt()
    setCompoundDrawablesRelative(null,null,indicator,null)
}

// Системный диалог сохраняет обработку клавиатуры и прокрутку длинных списков.
internal fun panelDialog(owner:Activity, theme:Look?):AlertDialog.Builder {
    theme ?: return AlertDialog.Builder(owner)
    val dp=owner.resources.displayMetrics.density
    val style=if (theme.dark) android.R.style.Theme_Material_Dialog_Alert
        else android.R.style.Theme_Material_Light_Dialog_Alert
    return object:AlertDialog.Builder(owner, style) {
        override fun setTitle(title:CharSequence?):AlertDialog.Builder {
            super.setTitle(title)
            return setCustomTitle(TextView(context).apply {
                text=title
                textSize=16f
                typeface=Typeface.DEFAULT_BOLD
                val pad=(16*dp).toInt()
                setPadding(pad,pad,pad,(8*dp).toInt())
                if (android.os.Build.VERSION.SDK_INT>=28) isAccessibilityHeading=true
            })
        }
        override fun show():AlertDialog {
            val dialog=super.show()
            dialog.window?.apply {
                setDimAmount(.4f)
                setBackgroundDrawable(GradientDrawable().apply {
                    cornerRadius=16*dp
                    setColor(theme.panel)
                    setStroke(dp.toInt(),theme.divider)
                })
                val width=owner.window.decorView.width
                if (width>48*dp) setLayout(minOf(460*dp,width-32*dp).toInt(),-2)
                theme.apply(decorView)
            }
            dialog.findViewById<TextView>(android.R.id.message)?.apply {
                textSize=14f
                setPadding((16*dp).toInt(),paddingTop,(16*dp).toInt(),paddingBottom)
            }
            dialog.listView?.apply {
                divider=null
                setOnHierarchyChangeListener(object:ViewGroup.OnHierarchyChangeListener {
                    override fun onChildViewAdded(parent:View, child:View) {
                        theme.apply(child)
                        if (child is TextView) {
                            child.textSize=14f
                            child.minHeight=(48*dp).toInt()
                            child.layoutParams?.height=ViewGroup.LayoutParams.WRAP_CONTENT
                            child.setPadding((16*dp).toInt(),(8*dp).toInt(),(16*dp).toInt(),(8*dp).toInt())
                            if (child is CheckedTextView) child.panelCheck(theme)
                        }
                    }
                    override fun onChildViewRemoved(parent:View, child:View) {}
                })
            }
            for (id in listOf(AlertDialog.BUTTON_NEGATIVE,AlertDialog.BUTTON_NEUTRAL,AlertDialog.BUTTON_POSITIVE)) {
                dialog.getButton(id)?.panelAction(theme,id==AlertDialog.BUTTON_POSITIVE)
            }
            return dialog
        }
    }
}

internal class Look(context: Context, val data: JSONObject, previous: Look?) {
    private val season = data.getInt("scene")
    val scene: Bitmap? = when {
        season < 0 -> null
        previous?.season == season -> previous.scene
        else -> Native.scene(season).let {
            BitmapFactory.decodeByteArray(it,0,it.size) ?: run {
                Toast.makeText(context,ui(R.string.p_couldnt_open_seasonal_artwork),Toast.LENGTH_SHORT).show()
                null
            }
        }
    }
    val dark = when (data.getString("shade")) {
        "light" -> false
        "system" -> (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) ==
            Configuration.UI_MODE_NIGHT_YES
        else -> true
    }
    private val colors = data.getJSONObject(if (dark) "dark" else "light")
    val opacity = colors.getInt("artAlpha")
    val text = colors.getLong("text").toInt()
    val secondary = if (dark) 0xffb6b9c3.toInt() else 0xff50525c.toInt()
    val danger = if (dark) 0xffff7777.toInt() else 0xffb72222.toInt()
    val divider = if (dark) 0x14ffffff else 0x17000000
    val accent = colors.getLong("accent").toInt()
    val selected = colors.getLong("selection").toInt()
    val panel = colors.getLong("panel").toInt()
    val back = colors.getJSONArray("back").colors()
    val glass = colors.getJSONArray("glass").colors()
    val slope = data.getInt("slope")
    val active = data.getJSONObject("active")
    val line = active.getJSONArray("colors").colors()
    val motion = data.getBoolean("motion") && ValueAnimator.areAnimatorsEnabled()

    private fun styleSwitch(view: Switch, rail:Drawable.ConstantState?):Drawable.ConstantState? {
        val dp=view.resources.displayMetrics.density
        val on=intArrayOf(android.R.attr.state_checked)
        val off=intArrayOf()
        val edge=(3*dp).toInt()
        val gap=(8*dp).toInt()
        view.background=GradientDrawable().apply {
            cornerRadius=8*dp
            setColor(ColorStateList(arrayOf(intArrayOf(android.R.attr.state_pressed),
                intArrayOf(android.R.attr.state_focused),intArrayOf(android.R.attr.state_hovered),off),
                intArrayOf(divider,selected,divider,Color.TRANSPARENT)))
        }
        view.setPadding(0,gap,0,gap)
        view.showText=false
        view.switchMinWidth=(40*dp).toInt()
        view.switchPadding=(12*dp).toInt()
        view.splitTrack=false
        view.trackTintList=null
        val track=rail?.newDrawable(view.resources) ?: gradient(line,2).apply {
            cornerRadius=7*dp
        }.raster(view.context,(40*dp).toInt(),(22*dp).toInt())
        view.trackDrawable=StateListDrawable().apply {
            addState(on,track)
            addState(off,GradientDrawable().apply {
                setColor(text and 0xffffff or 0x17000000)
                cornerRadius=7*dp
                setSize((40*dp).toInt(),(22*dp).toInt())
            })
            state=view.drawableState
            if (motion) setEnterFadeDuration(150)
        }
        val thumb=GradientDrawable().apply {
            cornerRadius=5*dp
            setColor(Color.WHITE)
            setSize((16*dp).toInt(),(16*dp).toInt())
        }
        view.thumbDrawable=LayerDrawable(arrayOf(thumb)).apply {
            setLayerInset(0,edge,edge,edge,edge)
            setPadding(0,0,0,0)
        }
        view.thumbTintList=ColorStateList(arrayOf(on,off),
            intArrayOf(data.getLong("onRun").toInt(),text and 0xffffff or 0xab000000.toInt()))
        return track.constantState
    }

    fun inputField(field:EditText) {
        val dp=field.resources.displayMetrics.density
        fun box(edge:Int)=GradientDrawable().apply {
            setColor(divider)
            setStroke(dp.toInt(),edge)
            cornerRadius=8*dp
        }
        field.background=StateListDrawable().apply {
            addState(intArrayOf(android.R.attr.state_focused),box(accent))
            addState(intArrayOf(),box(Color.TRANSPARENT))
        }
        field.setPadding((12*dp).toInt(),0,(12*dp).toInt(),0)
        field.minimumHeight=(48*dp).toInt()
        field.textSize=14f
        field.setHintTextColor(secondary)
    }

    fun menu(anchor:View, labels:List<String>, selected:Int=-1, end:Boolean=false,
             preview:((Int)->Drawable)?=null, destructive:Int=-1, choose:(Int)->Unit):PopupWindow {
        val context=anchor.context
        val dp=context.resources.displayMetrics.density
        fun px(n:Int)=(n*dp).toInt()
        val rows=ListView(context).apply {
            divider=null
            setPadding(px(4),px(4),px(4),px(4))
            clipToPadding=true
            adapter=object:BaseAdapter() {
                override fun getCount()=labels.size
                override fun getItem(i:Int)=labels[i]
                override fun getItemId(i:Int)=i.toLong()
                override fun getView(i:Int,old:View?,parent:ViewGroup):View {
                    val chosen=i==selected
                    val row=old as? TextView ?: TextView(context).apply {
                        gravity=Gravity.CENTER_VERTICAL
                        textSize=14f
                        maxLines=2
                        ellipsize=android.text.TextUtils.TruncateAt.END
                        compoundDrawablePadding=px(12)
                        setPadding(px(12),px(6),px(12),px(6))
                        minHeight=px(48)
                        layoutParams=AbsListView.LayoutParams(-1,-2)
                    }
                    row.text=labels[i]
                    row.setTextColor(if (i==destructive) danger else text)
                    row.setTypeface(Typeface.DEFAULT,if (chosen) Typeface.BOLD else Typeface.NORMAL)
                    row.background=if (chosen) GradientDrawable().apply {
                        setColor(text and 0xffffff or 0x26000000); cornerRadius=8*dp
                    } else null
                    val tick=if (!chosen) null else context.getDrawable(R.drawable.panel_check)?.mutate()?.apply {
                        setBounds(0,0,px(18),px(18)); setTint(accent)
                    }
                    row.setCompoundDrawables(preview?.invoke(i),null,tick,null)
                    return row
                }
            }
        }
        val width=minOf(px(268),anchor.rootView.width-px(24))
        val menu=PopupWindow(rows,width,-2,true)
        menu.setBackgroundDrawable(GradientDrawable().apply {
            setColor(panel); cornerRadius=12*dp
            setStroke(px(1),divider)
        })
        val limit=minOf(menu.getMaxAvailableHeight(anchor),px(8)+8*px(48))
        rows.measure(View.MeasureSpec.makeMeasureSpec(width,View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(limit.coerceAtLeast(0),View.MeasureSpec.AT_MOST))
        menu.height=rows.measuredHeight
        menu.elevation=8*dp
        menu.isOutsideTouchable=true
        menu.animationStyle=0
        if (motion) {
            menu.enterTransition=android.transition.Fade().setDuration(150)
            menu.exitTransition=android.transition.Fade().setDuration(120)
        }
        rows.setOnItemClickListener { _,_,index,_ -> menu.dismiss(); choose(index) }
        menu.showAsDropDown(anchor,0,0,if (end) Gravity.END else Gravity.START)
        if (selected>0 && menu.height>=limit) rows.setSelection(selected-1)
        return menu
    }

    fun feedback(icon:Drawable):Drawable=if (motion) {
        if (icon is PressIcon) icon else PressIcon(icon)
    } else if (icon is PressIcon) icon.drawable ?: icon else icon

    fun apply(view: View) {
        // В пределах одной палитры у всех тумблеров общие пиксели, состояния раздельные.
        var rail:Drawable.ConstantState?=null
        fun visit(view:View) {
            if (view is SettingSlider) view.palette(this)
            else if (view is GlyphButton) view.palette(this)
            else if (view is Button && view.tag=="panelAction") view.panelAction(this,false)
            else if (view is TextView) {
                view.setTextColor(text)
                val icons=view.compoundDrawables
                val start=icons[0]
                if (start is android.graphics.drawable.VectorDrawable || start is PressIcon) {
                    val shown=if (view.isClickable) feedback(start) else start
                    shown.setTint(secondary)
                    if (shown!==start) view.setCompoundDrawables(shown,icons[1],icons[2],icons[3])
                }
                if (view is EditText) view.setHintTextColor(secondary)
                if (view is Button && view !is CompoundButton)
                    view.backgroundTintList = ColorStateList.valueOf(if (view.isSelected) selected else panel)
                if (view is CheckedTextView) {
                    view.checkMarkTintList=ColorStateList.valueOf(accent)
                    view.textSize=14f
                }
                if (view is CheckBox) view.buttonTintList = ColorStateList.valueOf(accent)
                if (view is Switch) rail=styleSwitch(view,rail)
            } else if (view is SeekBar) {
                view.progressTintList = ColorStateList.valueOf(accent)
                view.thumbTintList = ColorStateList.valueOf(accent)
            } else if (view is ViewGroup && view !is GridView) {
                if (view is SwitchStrip) view.palette(this)
                for (i in 0 until view.childCount) visit(view.getChildAt(i))
            }
        }
        visit(view)
    }
}

// Рисунок общий с полосой времени и настройками. При переходе храним только две темы.
internal open class ThemeLayout(context: Context) : LinearLayout(context) {
    var panel: View? = null
    var libraryWidth:Int?=null
        set(value) {
            if (field==value) return
            field=value
            invalidate()
        }

    override fun dispatchDraw(canvas:Canvas) {
        val edge=libraryWidth ?: return super.dispatchDraw(canvas)
        canvas.save()
        canvas.clipRect(0,0,edge,height)
        super.dispatchDraw(canvas)
        canvas.restore()
    }
    private var current: Look? = null
    private class Layers(look: Look) {
        val back = gradient(look.back,look.slope)
        val glass = gradient(look.glass,look.slope)
        val scene = look.scene
        val opacity = look.opacity
    }
    private var previous: Layers? = null
    private var layers: Layers? = null
    private val paint = Paint(Paint.FILTER_BITMAP_FLAG)
    private val landscape = Rect(0,0,768,224)
    private val destination = Rect()
    private val clip = Path()
    private val panelClip = Path()
    private val border = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style=Paint.Style.STROKE
        strokeWidth=resources.displayMetrics.density
    }
    private var progress = 1f
    private val fill = ValueAnimator.ofFloat(0f,1f).apply {
        duration = 320
        addUpdateListener {
            progress = it.animatedFraction
            if (progress >= 1f) previous = null
            invalidate()
        }
    }
    init {
        orientation = VERTICAL
        setWillNotDraw(false)
    }

    fun display(look: Look, animate: Boolean = true) {
        val old = current
        current = look
        fill.cancel()
        val moving = animate && look.motion && old != null && old.dark == look.dark &&
            (old.scene !== look.scene || old.slope != look.slope || !old.back.contentEquals(look.back))
        previous = if (moving) layers else null
        layers = Layers(look)
        progress = if (moving) 0f else 1f
        if (moving) fill.start()
        invalidate()
    }

    override fun onDetachedFromWindow() {
        fill.end()
        previous = null
        super.onDetachedFromWindow()
    }

    private fun paint(canvas: Canvas, pair: Layers) {
        fun draw(layer: GradientDrawable) {
            if (layer.bounds.width()!=width || layer.bounds.height()!=height) {
                layer.setBounds(0,0,width,height)
                layer.gradientRadius = minOf(width,height)*.9f
            }
            layer.draw(canvas)
        }
        draw(pair.back)
        val bar = panel ?: return
        if (bar.visibility!=View.VISIBLE) return
        libraryWidth?.let { canvas.clipRect(0,0,it,height) }
        val scene = pair.scene
        if (scene != null && bar.top > height/4) {
            // На узком экране оставляем солнце справа и обрезаем края.
            val w = minOf(maxOf(width, height*4/5), width*3/2)
            val h = w*224/768
            val x = (width-w)*2/3
            destination.set(x,bar.top-h,x+w,bar.top)
            paint.alpha = pair.opacity
            canvas.drawBitmap(scene,landscape,destination,paint)
        }
        canvas.save()
        val radius=18*resources.displayMetrics.density
        panelClip.rewind()
        panelClip.addRoundRect(bar.left.toFloat(),bar.top.toFloat(),bar.right.toFloat(),bar.bottom.toFloat(),
            radius,radius,Path.Direction.CW)
        canvas.clipPath(panelClip)
        draw(pair.glass)
        border.color=if (current?.dark==false) 0x21000000 else 0x21ffffff
        canvas.drawPath(panelClip,border)
        canvas.restore()
    }

    override fun onDraw(canvas: Canvas) {
        val next = layers ?: return canvas.drawColor(0xff141518.toInt())
        previous?.let {
            canvas.save()
            paint(canvas,it)
            canvas.restore()
        }
        canvas.save()
        if (progress < 1f) {
            val w = width.toFloat()
            val h = height.toFloat()
            val t = progress
            val slope = current!!.slope
            clip.rewind()
            when (slope) {
                0 -> canvas.clipRect(0f,h*(1-t),w,h)
                1 -> canvas.clipRect(0f,0f,w,h*t)
                2 -> canvas.clipRect(0f,0f,w*t,h)
                3 -> canvas.clipRect(w*(1-t),0f,w,h)
                else -> {
                    if (slope==6) clip.addCircle(w/2,h/2,kotlin.math.hypot(w,h)*t/2,Path.Direction.CW)
                    else {
                        val y = if (slope==4) h else 0f
                        clip.moveTo(0f,y)
                        clip.lineTo(2*w*t,y)
                        clip.lineTo(0f,y+(if (slope==4) -2 else 2)*h*t)
                        clip.close()
                    }
                    canvas.clipPath(clip)
                }
            }
        }
        paint(canvas,next)
        canvas.restore()
    }
}

// Короткая шкала в очереди и образце темы. Меняется только заполненная часть.
internal class ProgressLine(context:Context,private val track:Boolean):View(context) {
    private val paint=Paint(Paint.ANTI_ALIAS_FLAG)
    private val radius=1.5f*resources.displayMetrics.density
    private var line:GradientDrawable?=null
    var max=1
        set(value) { if (field!=value) { field=value; invalidate() } }
    var progress=0
        set(value) {
            if (field == value) return
            val redraw = isShown && fillWidth(field) != fillWidth(value)
            field = value
            if (redraw) invalidate()
        }
    private fun fillWidth(position: Int) =
        (width.toLong() * position / max.coerceAtLeast(1)).toInt().coerceIn(0, width)
    fun palette(look:Look) {
        line=gradient(look.line,2).apply { cornerRadius=radius }
        paint.color=if (look.dark) 0x1affffff else 0x19000000
        invalidate()
    }
    override fun onDraw(canvas:Canvas) {
        val y=height*.5f
        if (track) canvas.drawRoundRect(0f,y-radius,width.toFloat(),y+radius,radius,radius,paint)
        val end = fillWidth(progress)
        if (end>0) line?.apply {
            setBounds(0,(y-radius).toInt(),end,(y+radius).toInt())
            draw(canvas)
        }
    }
}

internal class Appearance(private val owner:Activity,private val screen:ThemeLayout,
    private val buildOptions:(Appearance, Playback, Int)->Unit, private val send:(JSONObject)->Unit) {
    private val context get()=owner
    var onDismiss:()->Unit={}
    private var closing=false
    private val Int.dp get() = (this * context.resources.displayMetrics.density).toInt()
    private val root = ThemeLayout(context)
    private val form = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
    private lateinit var look: Look
    private val data get() = look.data
    private val choices get() = data.getJSONArray("choices")
    private fun change(key: String, value: Any) = send(JSONObject().put(key,value))
    private fun label(title: String) = TextView(context).also {
        it.text = title
        it.textSize=14f
        it.setPadding(4.dp,8.dp,4.dp,4.dp)
        form.addView(it)
    }
    private fun settingButton(action: () -> Unit) = Button(context,null,0).apply {
        isFocusable=true
        minHeight=48.dp
        textSize=14f
        gravity=Gravity.CENTER_VERTICAL
        setOnClickListener { action() }
        form.addView(this)
    }
    private fun check(title: String, key: String) = Switch(context,null,0).apply {
        isFocusable=true
        gravity=Gravity.CENTER_VERTICAL
        minHeight=48.dp
        textSize=14f
        text = title
        setOnClickListener { change(key,isChecked) }
        form.addView(this)
    }
    private var popup:PopupWindow?=null
    private fun select(anchor:View,values:List<String>,selected:Int,done:(Int)->Unit) {
        popup?.dismiss()
        popup=look.menu(anchor,values,selected,end=true) { if (it!=selected) done(it) }
    }

    var syncSleep: (() -> Unit)? = null

    private fun choiceRow(tab:Int,title:String,words:String,symbol:Int):TextView {
        val row=TextView(context).apply {
            minHeight=48.dp
            textSize=14f
            gravity=Gravity.CENTER_VERTICAL
            tag=(title+" "+words).lowercase().replace('ё','е')
            isFocusable=true
        }
        row.setPadding(0,8.dp,0,8.dp)
        row.settingIcon(symbol)
        whenShown(row) { row.setCompoundDrawables(row.compoundDrawables[0],null,expandIcon(),null) }
        cards[tab].addView(row)
        return row
    }

    private var syncOutput: ((Int)->Unit)? = null

    fun audioOutput(tab:Int,player:Playback) {
        val title=ui(R.string.audio_output)
        val system=ui(R.string.output_system)
        val row=choiceRow(tab,title,system,R.drawable.panel_volume)
        fun devices() = context.getSystemService(AudioManager::class.java)
            .getDevices(AudioManager.GET_DEVICES_OUTPUTS).filter { device ->
                when (device.type) {
                    AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE,
                    AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES,
                    AudioDeviceInfo.TYPE_BLUETOOTH_A2DP, AudioDeviceInfo.TYPE_USB_DEVICE,
                    AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_USB_ACCESSORY,
                    AudioDeviceInfo.TYPE_HDMI, AudioDeviceInfo.TYPE_HDMI_ARC, AudioDeviceInfo.TYPE_HDMI_EARC,
                    AudioDeviceInfo.TYPE_LINE_ANALOG, AudioDeviceInfo.TYPE_LINE_DIGITAL,
                    AudioDeviceInfo.TYPE_BLE_HEADSET, AudioDeviceInfo.TYPE_BLE_SPEAKER,
                    AudioDeviceInfo.TYPE_HEARING_AID, AudioDeviceInfo.TYPE_DOCK -> true
                    else -> false
                }
            }
        fun label(device:AudioDeviceInfo) = when (device.type) {
            AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE -> ui(R.string.output_speaker)
            AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> ui(R.string.output_wired)
            else -> device.productName.toString().ifBlank { ui(R.string.audio_output)+" "+device.id }
        }
        var shown=-1
        fun display(id:Int) {
            if (shown==id) return
            shown=id
            val device=if (id==0) null else devices().find { it.id==id }
            row.text=title+"  ·  "+(device?.let(::label) ?: system)
        }
        syncOutput=::display
        display(player.state?.output ?: 0)
        row.setOnClickListener {
            val list=devices()
            val names=list.map(::label)
            val labels=names.mapIndexed { i,name -> if (names.count { it==name }>1) "$name · ${list[i].id}" else name }
            val index=list.indexOfFirst { it.id==player.state?.output }+1
            select(row,listOf(system)+labels,index) { choice ->
                player.send(Action.OUTPUT,list.getOrNull(choice-1)?.id?.toLong() ?: 0L)
            }
        }
    }

    fun choice(tab:Int,title:String,words:String,options:List<String>,initial:Int,
               symbol:Int=if (options.size>2) R.drawable.panel_grid else R.drawable.panel_trash,
               apply:(Int)->Unit): (Int) -> Unit {
        var index=initial
        val row=choiceRow(tab,title,words,symbol)
        fun display() { row.text=title+"  ·  "+options[index] }
        display()
        row.setOnClickListener {
            select(row,options,index) {
                index=it
                display()
                apply(it)
            }
        }
        return { next -> if (index != next) { index=next; display() } }
    }

    private val labels = listOf(ui(R.string.p_bottom_to_top),ui(R.string.p_top_to_bottom),ui(R.string.p_left_to_right),ui(R.string.p_right_to_left),
        ui(R.string.p_diagonally_up),ui(R.string.p_diagonally_down),ui(R.string.p_from_the_center))
    private val shades = listOf("system","light","dark")
    private val shadeNames = listOf(ui(R.string.system_default),ui(R.string.p_light),ui(R.string.p_dark))
    private val tints = listOf("none","light","fair","strong")
    private val tintNames = listOf(ui(R.string.p_none),ui(R.string.p_subtle),ui(R.string.p_medium),ui(R.string.p_strong))
    private val shade:Button = settingButton { chooseShade() }
    private fun chooseShade()=select(shade.parent as View,shadeNames,shades.indexOf(data.getString("shade"))) {
        change("shade",shades[it])
    }
    private val palette = label(ui(R.string.p_color))
    private val colors = LinearLayout(context).apply {
        orientation=LinearLayout.VERTICAL
        form.addView(this)
    }
    private val actions = LinearLayout(context).also { form.addView(it) }
    private val seasons = LinearLayout(context).apply { orientation=LinearLayout.VERTICAL }
    private fun addRemoveButton() {
        val button=Button(context)
        button.text=ui(R.string.p_delete)
        button.isAllCaps=false
        button.setOnClickListener { removeTheme() }
        actions.addView(button,LinearLayout.LayoutParams(-1,-2))
    }
    private fun removeTheme() {
        val name = look.active.getString("name")
        panelDialog(owner,look).setMessage(ui(R.string.p_delete_theme, name)).setPositiveButton(ui(R.string.p_delete)) { _,_ ->
            change("remove",name)
        }.setNegativeButton(ui(R.string.p_cancel_label),null).show()
    }
    private val tint:Button = settingButton { chooseTint() }
    private fun chooseTint()=select(tint.parent as View,tintNames,data.getInt("tint")) { change("tint",tints[it]) }
    private val runs = check(ui(R.string.p_background_gradient),"runs")
    private val samples = label(ui(R.string.p_gradient_direction)).apply {
        minHeight=48.dp
        gravity=Gravity.CENTER_VERTICAL
        isFocusable=true
        setPadding(0,8.dp,0,8.dp)
        setOnClickListener {
            popup?.dismiss()
            popup=look.menu(this,labels,look.slope,true,::directionPreview) { index ->
                if (look.slope!=index) change("slope",directions[index])
            }
        }
    }

    private fun directionPreview(i:Int):Drawable {
        val start=look.line.first()
        val end=look.line.last()
        val palette=intArrayOf(look.panel,start,end)
        val fill=gradient(palette,i).apply {
            gradientRadius=24.dp.toFloat()
            cornerRadius=7.dp.toFloat()
        }
        val icon=if (i==6) R.drawable.panel_album else R.drawable.panel_arrow_up
        val symbol=requireNotNull(context.getDrawable(icon)).mutate()
        symbol.setTint(if (Color.luminance(start)>.35f) Color.BLACK else Color.WHITE)
        val angle=intArrayOf(0,180,90,270,45,135,0)[i].toFloat()
        val arrow=android.graphics.drawable.RotateDrawable().apply {
            drawable=symbol
            fromDegrees=angle
            toDegrees=angle
            level=10000
        }
        return LayerDrawable(arrayOf(fill,arrow)).apply {
            setLayerInset(1,16.dp,4.dp,16.dp,4.dp)
            setBounds(0,0,52.dp,28.dp)
        }
    }
    private val blur = check(ui(R.string.p_glass_blur),"blur")
    private val amount = label("")
    private val veil = SettingSlider(context).apply {
        contentDescription = ui(R.string.p_glass_opacity)
        max = 15
        setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
            var dragging = false
            override fun onProgressChanged(bar: SeekBar, n: Int, user: Boolean) {
                amount.text = ui(R.string.p_glass_opacity_value, 85+n)
                if (user && !dragging) change("veil",(85+n)/100.0)
            }
            override fun onStartTrackingTouch(bar: SeekBar) { dragging = true }
            override fun onStopTrackingTouch(bar: SeekBar) {
                dragging = false
                change("veil",(85+bar.progress)/100.0)
            }
        })
        form.addView(this,-1,48.dp)
    }
    private val motion = check(ui(R.string.p_animations),"motion")
    private val tips = check(ui(R.string.p_long_press_tooltips),"tips")

    private val titles=listOf(ui(R.string.p_appearance),ui(R.string.p_collection),ui(R.string.p_playback),ui(R.string.p_library),ui(R.string.p_network),ui(R.string.p_player_data))
    private val icons=listOf(R.drawable.panel_brush,R.drawable.panel_sparkles,R.drawable.panel_play,
        R.drawable.panel_library,R.drawable.panel_globe,R.drawable.panel_box)
    private val tabs=SwitchStrip(context,true)
    private val rail=HorizontalScrollView(context)
    private var search:EditText?=null
    private val prepare=mutableMapOf<View,()->Unit>()
    private val checks=mutableMapOf<TextView,(State)->Boolean>()
    private var boundPlayer: Playback? = null
    private var boundReady = false

    fun options(player:Playback) {
        val ready = player.state != null
        if (boundPlayer === player && boundReady == ready) return
        // На паузе Android может пересоздать службу за время перехода в браузер.
        // Оставляем текущую вкладку и поиск, заменяем строки с прежними обработчиками.
        val replacing = boundPlayer != null
        if (replacing) {
            syncSleep = null
            syncOutput = null
            checks.clear()
            prepare.keys.retainAll(setOf(seasons))
            for (i in 1 until cards.size) cards[i].removeAllViews()
            cards[1].addView(seasons)
        }
        boundPlayer = player
        boundReady = ready
        for (i in 1 until cards.size) whenShown(cards[i]) {
            buildOptions(this, player, i)
            look.apply(cards[i])
        }
        if (replacing) showPage()
    }
    fun whenShown(group:View,build:()->Unit) { prepare[group]=build }
    private val content=ScrollView(context)
    private val page=LinearLayout(context).apply { orientation=LinearLayout.VERTICAL }
    private val cards=List(titles.size) { if (it==0) form else LinearLayout(context).apply { orientation=LinearLayout.VERTICAL } }
    private val empty=TextView(context).apply { text=ui(R.string.p_no_results) }
    private val sample=LinearLayout(context).apply { orientation=LinearLayout.VERTICAL }
    private val cover=ImageView(context)
    private val title=TextView(context)
    private val artist=TextView(context)
    private val trackBar=ProgressLine(context,true)
    private val keys=LinearLayout(context).apply { isBaselineAligned=false }
    private var current=0
    val activePage get() = if (closing) -1 else current
    private val values=mutableMapOf<TextView,TextView>()
    private val close=TextView(context)
    private val lineColor get()=look.divider
    private fun rounded(bg:Int,radius:Int,edge:Int=lineColor)=GradientDrawable().apply {
        setColor(bg)
        setStroke(1.dp,edge)
        cornerRadius=radius.dp.toFloat()
    }
    // Углы общей рамки рисуем один раз в плотности экрана. Растягиваются только прямые участки.
    private fun cardRim(): () -> Drawable {
        val corner=15.dp
        val size=2*corner+2
        val tile=Bitmap.createBitmap(size,size,Bitmap.Config.ARGB_8888)
        rounded(Color.TRANSPARENT,14).apply {
            setBounds(0,0,size,size)
            draw(Canvas(tile))
        }
        tile.prepareToDraw()
        val cuts=intArrayOf(0,corner,size-corner,size)
        return { object:BitmapDrawable(context.resources,tile) {
            private val src=Rect()
            private val dst=Rect()
            override fun draw(canvas:Canvas) {
                val dx=bounds.width()-size
                val dy=bounds.height()-size
                for (y in 0..2) for (x in 0..2) {
                    if (x==1 && y==1) continue
                    src.set(cuts[x],cuts[y],cuts[x+1],cuts[y+1])
                    dst.set(src.left+if (x==2) dx else 0,src.top+if (y==2) dy else 0,
                        src.right+if (x>0) dx else 0,src.bottom+if (y>0) dy else 0)
                    dst.offset(bounds.left,bounds.top)
                    canvas.drawBitmap(tile,src,dst,null)
                }
            }
        } }
    }

    private fun icon(id:Int,color:Int)=requireNotNull(context.getDrawable(id)).mutate().apply {
        setBounds(0,0,18.dp,18.dp)
        setTint(color)
    }
    private fun expandIcon()=android.graphics.drawable.RotateDrawable().apply {
        drawable=icon(R.drawable.panel_chevron,look.secondary)
        fromDegrees=90f
        toDegrees=90f
        level=10000
        setBounds(0,0,16.dp,16.dp)
    }
    private fun showPage() {
        val words=search?.text?.toString().orEmpty().lowercase().replace('ё','е').trim().split(' ')
        val filtering=words.first().isNotEmpty()
        var any=false
        tabs.select(current)
        for ((i,card) in cards.withIndex()) {
            val active=current==i
            val tab=tabs.getChildAt(i) as TextView
            val color=if (active) look.text else look.secondary
            tab.setTextColor(color)
            val before=tab.compoundDrawables[0]
            val symbol=look.feedback(before ?: icon(icons[i],color))
            symbol.setTint(color)
            if (symbol!==before) tab.setCompoundDrawables(symbol,null,null,null)
            if (active || filtering) prepare.remove(card)?.invoke()
            var found=false
            for (j in 0 until card.childCount) {
                val row=card.getChildAt(j)
                val tag=row.tag as? String
                if (tag==null && i==0) {
                    found=found || words.all { it in ui(R.string.p_appearance_keywords) }
                    continue
                }
                val match=words.all { it in (titles[i].lowercase()+" "+tag.orEmpty()) }
                if (match && (filtering || active)) prepare.remove(row)?.invoke()
                row.visibility=if (match) View.VISIBLE else View.GONE
                found=found || match
            }
            val on=if (filtering) found else active
            any=any || on
            card.visibility=if (on) View.VISIBLE else View.GONE
            page.getChildAt(page.indexOfChild(card)-if (i==0) 2 else 1).visibility=card.visibility
        }
        sample.visibility=if (current==0 && !filtering) View.VISIBLE else View.GONE
        empty.visibility=if (any) View.GONE else View.VISIBLE
    }

    fun group(tab:Int,words:String)=LinearLayout(context).apply {
        orientation=LinearLayout.VERTICAL
        tag=words.lowercase()
        cards[tab].addView(this)
    }

    fun option(tab:Int,name:String,words:String,on:((State)->Boolean)?,symbol:Int,run:()->Unit) {
        val row=TextView(context).apply {
            minHeight=48.dp
            textSize=14f
            gravity=Gravity.CENTER_VERTICAL
            setPadding(0,8.dp,0,8.dp)
            text=name.removeSuffix("…")
            // Иконки скрытых страниц загружаются при первом показе или поиске.
            whenShown(this) {
                val muted=look.secondary
                val trail=when {
                    on==null -> icon(R.drawable.panel_chevron,muted)
                    isSelected -> icon(R.drawable.panel_check,muted)
                    else -> null
                }
                compoundDrawablePadding=12.dp
                setCompoundDrawables(look.feedback(icon(symbol,muted)),null,trail,null)
            }
            tag=(name+" "+words).lowercase().replace('ё','е')
            if (on!=null) {
                checks[this]=on
                isSelected=boundPlayer?.state?.let(on)==true
            }
            isFocusable=true
            setOnClickListener { run() }
        }
        cards[tab].addView(row)
    }

    fun controls(sources:List<Button>,exit:()->Unit) {
        sources.forEach { source ->
            val original=source as GlyphButton
            val copy=GlyphButton(context,original.symbol,original.disc)
            copy.tag=original
            copy.contentDescription=source.contentDescription
            copy.setOnClickListener { original.callOnClick() }
            keys.addView(copy,LinearLayout.LayoutParams(0,40.dp,1f))
        }
        close.setOnClickListener { dismiss(); exit() }
    }

    fun playback(item:Track?,image:Drawable?,state:State?) {
        syncSleep?.invoke()
        syncOutput?.invoke(state?.output ?: 0)
        if (cover.tag!==item || (cover.drawable is NoCover && image is BitmapDrawable)) {
            cover.tag=item
            title.text=item?.title
            artist.text=item?.artist
            cover.setImageDrawable(image?.constantState?.newDrawable(context.resources) ?: NoCover(item?.title.orEmpty(),look.dark))
        }
        if (state==null) return
        trackBar.max=state.duration.toInt().coerceAtLeast(1)
        trackBar.progress=state.position.toInt()
        for (i in 0 until keys.childCount) {
            val copy=keys.getChildAt(i) as GlyphButton
            val original=copy.tag as GlyphButton
            copy.symbol=original.symbol
            copy.isActivated=original.isActivated
            if (copy.contentDescription!=original.contentDescription) copy.contentDescription=original.contentDescription
        }
        for ((row,checked) in checks) {
            val on=checked(state)
            if (row.isSelected==on) continue
            row.isSelected=on
            if (row !in prepare) row.setCompoundDrawables(row.compoundDrawables[0],null,
                if (on) icon(R.drawable.panel_check,look.secondary) else null,null)
        }
    }

    init {
        root.isClickable=true
        for (field in listOf(shade,palette,tint)) {
            val position=form.indexOfChild(field)
            form.removeView(field)
            val row=LinearLayout(context).apply { gravity=Gravity.CENTER_VERTICAL; isBaselineAligned=false }
            row.minimumHeight=48.dp
            form.addView(row,position,LinearLayout.LayoutParams(-1,-2))
            row.addView(field,LinearLayout.LayoutParams(0,-2,1f))
            val value=TextView(context).apply {
                minHeight=48.dp
                gravity=Gravity.CENTER_VERTICAL
                setPadding(8.dp,0,0,0)
                compoundDrawablePadding=4.dp
                textSize=14f
                setSingleLine()
                ellipsize=android.text.TextUtils.TruncateAt.END
                maxWidth=context.resources.displayMetrics.widthPixels/3
                if (field!=palette) setOnClickListener { field.performClick() }
            }
            values[field]=value
            row.addView(value)
        }
        palette.gravity=Gravity.CENTER_VERTICAL
        palette.setPadding(0,0,0,0)
        val pad=12.dp
        content.isVerticalScrollBarEnabled=false
        val top=LinearLayout(context).apply { gravity=Gravity.CENTER_VERTICAL }
        val back=GlyphButton(context,R.drawable.panel_back)
        back.contentDescription=ui(R.string.p_back)
        back.setOnClickListener { dismiss(true) }
        top.addView(back,48.dp,48.dp)
        top.addView(TextView(context).apply {
            text=ui(R.string.p_settings)
            setTypeface(Typeface.DEFAULT,Typeface.BOLD)
            textSize=16f
        },LinearLayout.LayoutParams(0,-2,1f))
        val find=GlyphButton(context,R.drawable.panel_search)
        find.contentDescription=ui(R.string.p_search_settings)
        find.setOnClickListener {
            val search=search ?: EditText(context).also { search ->
                this.search=search
                search.hint=ui(R.string.p_search_settings)
                search.isSingleLine=true
                search.visibility=View.GONE
                search.addTextChangedListener(object:android.text.TextWatcher {
                    override fun beforeTextChanged(s:CharSequence?,start:Int,count:Int,after:Int) {}
                    override fun onTextChanged(s:CharSequence?,start:Int,before:Int,count:Int) {}
                    override fun afterTextChanged(s:android.text.Editable?) { showPage(); content.scrollTo(0,0) }
                })
                look.inputField(search)
                look.apply(search)
                root.addView(search,1,LinearLayout.LayoutParams(-1,40.dp).apply {setMargins(pad,2.dp,pad,10.dp)})
            }
            val open=search.visibility!=View.VISIBLE
            search.visibility=if (open) View.VISIBLE else View.GONE
            rail.visibility=if (open) View.GONE else View.VISIBLE
            find.symbol=if (open) R.drawable.panel_close else R.drawable.panel_search
            find.contentDescription=if (open) ui(R.string.p_close_search) else ui(R.string.p_search_settings)
            if (open) {
                search.requestFocus()
                context.getSystemService(android.view.inputmethod.InputMethodManager::class.java)
                    .showSoftInput(search,0)
            } else {
                search.text.clear()
                context.getSystemService(android.view.inputmethod.InputMethodManager::class.java)
                    .hideSoftInputFromWindow(search.windowToken,0)
            }
        }
        top.addView(find,48.dp,48.dp)
        root.addView(top,-1,56.dp)
        rail.isHorizontalScrollBarEnabled=false
        rail.addView(tabs)
        rail.setOnScrollChangeListener { _,_,_,_,_ -> tabs.invalidate() }
        root.addView(rail,LinearLayout.LayoutParams(-1,40.dp).apply { setMargins(pad,0,pad,8.dp) })
        page.setPadding(pad,8.dp,pad,12.dp)
        for ((i,name) in titles.withIndex()) {
            val tab=TextView(context,null,0).apply {
                text=when(i) { 2 -> ui(R.string.p_sound); 5 -> ui(R.string.p_data); else -> name }
                contentDescription=name
                textSize=13f
                gravity=Gravity.CENTER
                setTypeface(Typeface.create("sans-serif-medium",Typeface.NORMAL))
                compoundDrawablePadding=5.dp
                setPadding(13.dp,0,13.dp,0)
                isFocusable=true
                setOnClickListener {
                    if (current==i) return@setOnClickListener
                    current=i
                    showPage()
                    rail.smoothScrollTo((left+right-rail.width)/2,0)
                    content.scrollTo(0,0)
                    if (look.motion) {
                        page.alpha=.25f
                        page.animate().alpha(1f).setDuration(160).start()
                    }
                }
            }
            tabs.addView(tab,-2,40.dp)
            page.addView(TextView(context,null,0).apply {
                text=name.uppercase()
                textSize=12f
                letterSpacing=.06f
                gravity=Gravity.CENTER_VERTICAL
                alpha=.58f
                setPadding(4.dp,0,0,0)
                minHeight=28.dp
            },-1,-2)
            if (i==0) page.addView(sample,LinearLayout.LayoutParams(-1,-2).apply { bottomMargin=8.dp })
            cards[i].setPadding(pad,4.dp,pad,4.dp)
            page.addView(cards[i])
        }
        seasons.tag=ui(R.string.p_seasonal_keywords)
        cards[1].addView(seasons)
        page.addView(empty)
        val info=LinearLayout(context).apply { gravity=Gravity.CENTER_VERTICAL }
        info.addView(cover,56.dp,56.dp)
        val lines=LinearLayout(context).apply { orientation=LinearLayout.VERTICAL; setPadding(pad,0,0,0) }
        title.setTypeface(Typeface.DEFAULT,Typeface.BOLD)
        artist.textSize=12f
        artist.alpha=.68f
        for (v in listOf(title,artist)) {
            v.setSingleLine()
            v.ellipsize=android.text.TextUtils.TruncateAt.END
            lines.addView(v)
        }
        info.addView(lines)
        sample.setPadding(pad,pad,pad,8.dp)
        sample.addView(info,-1,-2)
        sample.addView(trackBar,-1,20.dp)
        sample.addView(keys,-1,40.dp)
        content.addView(page)
        root.addView(content,LinearLayout.LayoutParams(-1,0,1f))
        close.text=ui(R.string.p_close_player)
        close.textSize=13f
        close.setTypeface(Typeface.DEFAULT,Typeface.BOLD)
        close.gravity=Gravity.CENTER
        root.addView(close,-1,48.dp)
        tint.settingIcon(R.drawable.panel_bucket)
        runs.settingIcon(R.drawable.panel_gradient)
        samples.settingIcon(R.drawable.panel_arrow_up)
        blur.settingIcon(R.drawable.panel_blur)
        amount.setPadding(0,8.dp,0,0)
        amount.settingIcon(R.drawable.panel_drop)
        motion.settingIcon(R.drawable.panel_animation)
        tips.settingIcon(R.drawable.panel_hand)
    }

    private fun insets() {
        root.setPadding((screen.paddingLeft-8.dp).coerceAtLeast(0),screen.paddingTop,
            (screen.paddingRight-8.dp).coerceAtLeast(0),screen.paddingBottom)
    }

    fun measure() {
        insets()
        fun exact(size:Int)=View.MeasureSpec.makeMeasureSpec(size,View.MeasureSpec.EXACTLY)
        root.measure(exact(screen.width),exact(screen.height))
    }

    // Одна поверхность с библиотекой. Отдельное окно и второй переход системы здесь лишние.
    fun show(tab:Int) {
        if (tab in titles.indices && current!=tab) {
            current=tab
            showPage()
            rail.post {
                val target=tabs.getChildAt(current)
                rail.scrollTo((target.left+target.right-rail.width)/2,0)
            }
        }
        if (look.motion) root.translationX=screen.width.toFloat()
        insets()
        screen.importantForAccessibility=View.IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        owner.addContentView(root,ViewGroup.LayoutParams(-1,-1))
        if (look.motion) slide { screen.visibility=View.INVISIBLE }
        else screen.visibility=View.INVISIBLE
    }

    // На время движения у настроек и библиотеки один неподвижный градиент.
    // За настройками скрываем список, панель и сезонный рисунок.
    private fun slide(done:()->Unit) {
        root.setWillNotDraw(true)
        fun clipLibrary() { screen.libraryWidth=kotlin.math.ceil(root.translationX).toInt() }
        clipLibrary()
        root.animate().translationX(if (closing) root.width.toFloat() else 0f)
            .setDuration(if (closing) 230L else 280L)
            .setUpdateListener { clipLibrary() }
            .setInterpolator(if (closing) android.view.animation.AccelerateInterpolator(1.2f)
                else android.view.animation.DecelerateInterpolator(1.5f))
            .withEndAction {
                finishSlide()
                done()
            }.start()
    }

    private fun finishSlide() {
        root.animate().setUpdateListener(null)
        root.setWillNotDraw(false)
        screen.libraryWidth=null
    }

    fun dismiss(animate:Boolean=false) {
        if (root.parent==null || (animate && closing)) return
        closing=true
        popup?.dismiss()
        root.animate().cancel()
        finishSlide()
        screen.visibility=View.VISIBLE
        fun finish() {
            (root.parent as? ViewGroup)?.removeView(root)
            screen.importantForAccessibility=View.IMPORTANT_FOR_ACCESSIBILITY_AUTO
            onDismiss()
        }
        if (animate && look.motion) slide(::finish) else finish()
    }

    private var swatchChoices: String? = null
    private var swatchName: String? = null
    private var swatchInk: Int? = null

    private fun swatches(name:String) {
        val all = choices
        val builtins = data.getInt("builtins")
        val own = data.getInt("own")
        // Встроенные цвета постоянны, сезонные показаны отдельно.
        val serialized = if (own==all.length()) "" else buildString {
            for (i in own until all.length()) append(all.getJSONObject(i))
        }
        if (swatchChoices == serialized && swatchName == name && swatchInk == look.text) return
        swatchChoices = serialized
        swatchName = name
        swatchInk = look.text
        colors.removeAllViews()
        val config=context.resources.configuration
        val cellWidth=maxOf(76f,68f*config.fontScale)
        val count=((config.screenWidthDp-48)/cellWidth).toInt().coerceIn(2,5)
        // Между стандартными и своими палитрами лежат темы вкладки «Коллекция».
        val last=builtins+all.length()-own
        for (start in 0..last step count) {
            val row=LinearLayout(context)
            row.isBaselineAligned=false
            row.weightSum=count.toFloat()
            row.minimumHeight=56.dp
            colors.addView(row,-1,-2)
            for (i in start..minOf(start+count-1,last)) {
                val choice=all.optJSONObject(if (i<builtins) i else own+i-builtins)
                val title=choice?.getString("name") ?: ui(R.string.p_custom)
                val selected=choice!=null && name==title
                val button=TextView(context,null,0).apply {
                    text=if (i<builtins) paletteLabel(title) else title
                    gravity=Gravity.CENTER_HORIZONTAL
                    textSize=12f
                    isFocusable=true
                    maxLines=1
                    setAutoSizeTextTypeUniformWithConfiguration(11,12,1,android.util.TypedValue.COMPLEX_UNIT_SP)
                    ellipsize=android.text.TextUtils.TruncateAt.END
                    if (selected) setTypeface(Typeface.DEFAULT,Typeface.BOLD)
                    val icon=if (choice==null) icon(R.drawable.panel_plus_circle,look.text)
                        else gradient(choice.getJSONArray("colors").colors(),5).apply {
                            shape=GradientDrawable.OVAL
                            if (selected) setStroke(2.dp,look.text)
                        }
                    val side=if (selected) 31.dp else 24.dp
                    icon.setBounds(0,0,side,side)
                    val gap=(31.dp-side)/2
                    setPadding(0,gap,0,6.dp)
                    compoundDrawablePadding=gap+4.dp
                    setCompoundDrawables(null,icon.raster(context,side,side),null,null)
                    setOnClickListener { if (choice==null) edit() else change("choose",title) }
                }
                row.addView(button,LinearLayout.LayoutParams(0,-2,1f))
            }
        }
    }

    private fun fillSeasons() {
        val count=data.getInt("own")-data.getInt("builtins")
        val dates=data.getJSONArray("seasons")
        seasons.removeAllViews()
        val symbols=intArrayOf(R.drawable.panel_snowflake,R.drawable.panel_heart_full,R.drawable.panel_sun,
            R.drawable.panel_flower,R.drawable.panel_smile,R.drawable.panel_egg,R.drawable.panel_terminal,
            R.drawable.panel_moon,R.drawable.panel_tie)
        seasons.addView(TextView(context).apply {
            text=ui(R.string.p_themes_collected_of, count, dates.length())+ui(R.string.p_season_dates_hint)
            textSize=13f
            compoundDrawablePadding=12.dp
            setCompoundDrawables(icon(R.drawable.panel_sparkles,look.accent),null,null,null)
            setPadding(0,12.dp,0,8.dp)
        })
        seasons.addView(ProgressBar(context,null,android.R.attr.progressBarStyleHorizontal).apply {
            max=dates.length()
            progress=count
            progressTintList=ColorStateList.valueOf(look.line.first())
            progressBackgroundTintList=ColorStateList.valueOf(lineColor)
        },-1,12.dp)
        val palettes=(data.getInt("builtins") until data.getInt("own"))
            .map { choices.getJSONObject(it) }.associateBy { it.getString("name") }
        for (owned in listOf(true,false)) {
            var first=true
            for (i in 0 until dates.length()) {
                val season=dates.getJSONObject(i)
                if (season.getBoolean("available")!=owned) continue
                if (first && !owned) seasons.addView(TextView(context).apply {
                    text=ui(R.string.p_upcoming_themes)
                    textSize=12f
                    alpha=.6f
                    setPadding(0,18.dp,0,6.dp)
                })
                first=false
                val name=season.getString("name")
                val active=name==look.active.getString("name")
                val value=if (!owned) ui(R.string.p_unlocks) else if (active) ui(R.string.p_active) else ui(R.string.p_season)
                val row=LinearLayout(context).apply {
                    gravity=Gravity.CENTER_VERTICAL
                    minimumHeight=64.dp
                    setPadding(0,8.dp,0,8.dp)
                    if (owned && !active) setOnClickListener { change("choose",name) }
                }
                val symbol=symbols.getOrElse(i) { R.drawable.panel_sparkles }
                val preview=ImageView(context).apply {
                    setImageDrawable(icon(symbol,look.text))
                    alpha=if (owned) 1f else .62f
                }
                row.addView(preview,LinearLayout.LayoutParams(28.dp,28.dp).apply { marginEnd=12.dp })
                row.addView(TextView(context).apply {
                    textSize=14f
                    val label=paletteLabel(name)
                    text=android.text.SpannableStringBuilder(label).apply {
                        append("\n"+value+season.getString("dates"))
                        setSpan(android.text.style.RelativeSizeSpan(.84f),label.length,length,0)
                        setSpan(android.text.style.ForegroundColorSpan(look.secondary),label.length,length,0)
                    }
                    alpha=if (owned) 1f else .68f
                },LinearLayout.LayoutParams(0,-2,1f))
                if (owned && !active) row.addView(TextView(context).apply {
                    text=ui(R.string.p_apply)
                    textSize=12f
                    gravity=Gravity.CENTER
                    setTypeface(Typeface.DEFAULT,Typeface.BOLD)
                    background=rounded(look.selected,9)
                    setPadding(7.dp,0,7.dp,0)
                    setOnClickListener { row.performClick() }
                },LinearLayout.LayoutParams(-2,36.dp).apply { marginStart=8.dp })
                val palette=palettes[name]
                row.addView(ImageView(context).apply {
                    if (palette==null) setImageDrawable(icon(R.drawable.panel_lock,look.text))
                    else background=gradient(palette.getJSONArray("colors").colors(),5).apply {
                        shape=GradientDrawable.OVAL
                        if (active) setStroke(2.dp,look.text)
                    }
                },LinearLayout.LayoutParams(22.dp,22.dp).apply { marginStart=8.dp })
                seasons.addView(row)
                if (owned) {
                    val current=look.scene?.takeIf { active }
                    if (current!=null) preview.setImageBitmap(Bitmap.createBitmap(current,768,0,128,128))
                    else java.util.concurrent.ForkJoinPool.commonPool().execute {
                        val bytes=Native.scene(i)
                        @Suppress("DEPRECATION")
                        val region=android.graphics.BitmapRegionDecoder.newInstance(bytes,0,bytes.size,false)
                        val image=try { region.decodeRegion(Rect(768,0,896,128),null) } finally { region.recycle() }
                        owner.runOnUiThread { if (!closing && image!=null && row.parent===seasons) preview.setImageBitmap(image) }
                    }
                }
                seasons.addView(View(context).apply { setBackgroundColor(lineColor) },-1,1.dp)
            }
        }
        look.apply(seasons)
    }

    fun display(value: Look) {
        if (::look.isInitialized && look===value) return
        look=value
        root.display(value)
        whenShown(seasons,::fillSeasons)
        shade.setCompoundDrawables(icon(R.drawable.panel_contrast,look.text),null,null,null)
        shade.compoundDrawablePadding=12.dp
        val shadeName=shadeNames[shades.indexOf(data.getString("shade"))]
        fun setting(label:TextView,key:String,value:String) {
            label.text=key
            values.getValue(label).text=value
        }
        setting(shade,ui(R.string.p_theme),shadeName)
        palette.setCompoundDrawables(icon(R.drawable.panel_palette,look.text),null,null,null)
        palette.compoundDrawablePadding=12.dp
        palette.minHeight=48.dp
        swatches(look.active.getString("name"))
        val name = look.active.getString("name")
        val custom = (data.getInt("own") until choices.length()).any {
            choices.getJSONObject(it).getString("name") == name
        }
        val paletteName=if (custom) name else paletteLabel(name)
        setting(palette,ui(R.string.p_color),paletteName)
        if (custom && actions.childCount==0) addRemoveButton()
        actions.visibility=if (custom) View.VISIBLE else View.GONE
        setting(tint,ui(R.string.p_background_tint),tintNames[data.getInt("tint")])
        runs.isChecked = data.getBoolean("runs")
        samples.visibility = if (runs.isChecked) View.VISIBLE else View.GONE
        samples.setCompoundDrawables(samples.compoundDrawables[0],null,directionPreview(look.slope).raster(context,52.dp,28.dp),null)
        samples.text=ui(R.string.p_gradient_direction)
        samples.contentDescription=ui(R.string.p_gradient_direction_value, labels[look.slope])
        blur.isChecked = data.getBoolean("blur")
        amount.visibility = if (blur.isChecked) View.VISIBLE else View.GONE
        veil.visibility = amount.visibility
        if (!veil.isPressed) {
            veil.progress = Math.round(data.getDouble("veil")*100).toInt()-85
            amount.text = ui(R.string.p_glass_opacity_value, 85+veil.progress)
        }
        motion.isChecked = data.getBoolean("motion")
        tips.isChecked = data.getBoolean("tips")
        look.apply(root)
        search?.let(look::inputField)
        for ((key,value) in values) {
            value.setTextColor(look.secondary)
            if (key!=palette) value.setCompoundDrawables(null,null,expandIcon(),null)
        }
        for (r in 0 until colors.childCount) {
            val row=colors.getChildAt(r) as LinearLayout
            for (i in 0 until row.childCount) {
                val swatch=row.getChildAt(i) as TextView
                if (swatch.text!=paletteName) swatch.setTextColor(look.secondary)
            }
        }
        val rim=cardRim()
        for (card in cards) {
            card.background=rounded(look.panel,14,Color.TRANSPARENT)
            card.foreground=rim()
            if (card!=form) for (i in 0 until card.childCount) {
                (card.getChildAt(i) as? TextView)?.compoundDrawables?.get(2)?.setTint(look.secondary)
            }
        }
        sample.background=rim()
        cover.background=rounded(look.panel,6,Color.TRANSPARENT)
        cover.clipToOutline=true
        (cover.drawable as? NoCover)?.recolor(look.dark)
        trackBar.palette(look)
        showPage()
    }

    private fun pick(field: EditText) {
        val hex = field.text.toString().removePrefix("#")
        val color = if (hex.matches(Regex("[0-9a-fA-F]{6}"))) Color.parseColor("#$hex") else look.line.first()
        val hsv = FloatArray(3)
        Color.colorToHSV(color,hsv)
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL; setPadding(16.dp,0,16.dp,0) }
        val preview = View(context)
        val fill=rounded(color,8)
        preview.background=fill
        box.addView(preview,-1,48.dp)
        listOf(ui(R.string.p_hue),ui(R.string.p_saturation),ui(R.string.p_brightness)).forEachIndexed { index, label ->
            box.addView(TextView(context).apply { text=label; textSize=14f; setPadding(0,12.dp,0,0) })
            box.addView(SettingSlider(context,withIcon=false).apply {
                contentDescription = label
                val scale = if (index==0) 1 else 100
                max = if (index==0) 359 else 100
                progress = Math.round(hsv[index]*scale)
                setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                    override fun onProgressChanged(bar: SeekBar, n: Int, user: Boolean) {
                        hsv[index] = n.toFloat()/scale
                        fill.setColor(Color.HSVToColor(hsv))
                    }
                    override fun onStartTrackingTouch(bar: SeekBar) {}
                    override fun onStopTrackingTouch(bar: SeekBar) {}
                })
            },-1,48.dp)
        }
        panelDialog(owner,look).setTitle(ui(R.string.p_theme_color)).setView(ScrollView(context).apply { addView(box) })
            .setPositiveButton(ui(R.string.p_done)) { _,_ -> field.setText("#%06X".format(Color.HSVToColor(hsv) and 0xffffff)) }
            .setNegativeButton(ui(R.string.p_cancel_label),null).show()
    }

    private fun edit() {
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL; setPadding(16.dp,0,16.dp,0) }
        val name = EditText(context).apply {
            look.inputField(this)
            hint = ui(R.string.p_theme_name)
            if (actions.visibility==View.VISIBLE) setText(look.active.getString("name"))
            box.addView(this,LinearLayout.LayoutParams(-1,-2).apply { bottomMargin=8.dp })
        }
        val line = look.active.getJSONArray("colors")
        val fields = List(5) { i ->
            val row=LinearLayout(context).apply {
                gravity=Gravity.CENTER_VERTICAL
                box.addView(this,LinearLayout.LayoutParams(-1,-2).apply { bottomMargin=8.dp })
            }
            val field = EditText(context).apply {
                look.inputField(this)
                hint = if (i==0) ui(R.string.p_primary_rrggbb) else ui(R.string.p_color_rrggbb, i+1)
                isSingleLine = true
                row.addView(this,LinearLayout.LayoutParams(0,-2,1f))
            }
            val swatch = TextView(context).apply {
                gravity=Gravity.CENTER
                textSize=18f
                isFocusable=true
                contentDescription = ui(R.string.p_choose_color, i+1)
                setOnClickListener { pick(field) }
                row.addView(this,48.dp,48.dp)
            }
            field.addTextChangedListener(object : android.text.TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) {}
                override fun afterTextChanged(s: android.text.Editable?) {
                    val hex = s.toString().removePrefix("#")
                    val valid = hex.matches(Regex("[0-9a-fA-F]{6}"))
                    swatch.text = if (valid) "" else "+"
                    val tile=rounded(if (valid) Color.parseColor("#$hex") else look.divider,8)
                    swatch.background=android.graphics.drawable.InsetDrawable(tile,8.dp)
                }
            })
            field.setText(if (i<line.length()) "#%06X".format(line.getLong(i) and 0xffffff) else "")
            field
        }
        val dialog = panelDialog(owner,look).setTitle(ui(R.string.p_custom_theme)).setView(ScrollView(context).apply { addView(box) })
            .setPositiveButton(ui(R.string.p_apply),null).setNegativeButton(ui(R.string.p_cancel),null)
            .setNeutralButton(ui(R.string.p_save_theme),null).show()
        val save=dialog.getButton(AlertDialog.BUTTON_NEUTRAL)
        save.isEnabled=name.text.isNotBlank()
        name.addTextChangedListener(object:android.text.TextWatcher {
            override fun beforeTextChanged(s:CharSequence?,start:Int,count:Int,after:Int) {}
            override fun onTextChanged(s:CharSequence?,start:Int,before:Int,count:Int) {}
            override fun afterTextChanged(s:android.text.Editable?) { save.isEnabled=!s.isNullOrBlank() }
        })
        val apply=View.OnClickListener { pressed ->
            val colors = JSONArray()
            for (field in fields) {
                val hex = field.text.toString().trim().removePrefix("#")
                if (hex.isEmpty() && field!==fields.first()) continue
                if (!hex.matches(Regex("[0-9a-fA-F]{6}"))) {
                    field.error = ui(R.string.p_invalid_hex_color)
                    return@OnClickListener
                }
                colors.put(Color.parseColor("#$hex").toLong() and 0xffffffffL)
            }
            if (pressed===save) change("custom",JSONObject().put("name",name.text.toString()).put("colors",colors))
            else change("palette",colors)
            dialog.dismiss()
        }
        save.setOnClickListener(apply)
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(apply)
    }
}
