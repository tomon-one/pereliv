"""Перерисовать ресурсы при изменении иллюстраций (pycairo и Pillow).
В каждом PNG слева панорама 768 × 224, справа сверху предмет 128 × 128.
"""
import io
import math
from pathlib import Path
from random import Random

import cairo
from PIL import Image

ink, white, gold = '202142', 'fff6df', 'ffbd44'


def paint(color, alpha=1):
    if isinstance(color, str):
        c.set_source_rgba(*(v / 255 for v in bytes.fromhex(color)), alpha)
    else:
        c.set_source(color)


def path(color, *pts, stroke=0, alpha=1):
    paint(color, alpha)
    c.move_to(*pts[0])
    for p in pts[1:]:
        if len(p) == 2:
            c.line_to(*p)
        else:
            c.curve_to(*p)
    if stroke:
        c.set_line_width(stroke)
        c.stroke()
    else:
        c.fill()


def oval(color, x, y, w, h=None, alpha=1):
    c.save()
    c.translate(x, y)
    c.scale(w, h or w)
    paint(color, alpha)
    c.arc(0, 0, 1, 0, math.tau)
    c.fill()
    c.restore()


def star(x, y, r, color=white):
    path(color, (x, y-r), (x+.23*r, y-.21*r), (x+.8*r, y), (x+.2*r, y+.22*r),
         (x, y+r), (x-.2*r, y+.22*r), (x-.8*r, y), (x-.2*r, y-.21*r))


def pine(x, y, h, color):
    for i in range(3):
        w = h * (.14 + .04*i)
        top = y - h + h*.26*i
        path(color, (x, top), (x+w, top+h*.48), (x-w, top+h*.48))


def heart(x, y, size, color):
    c.save()
    c.translate(x, y)
    c.scale(size, size)
    path(color, (0, 1), (-2, -.3, -.65, -1.5, 0, -.62), (.65, -1.5, 2, -.3, 0, 1))
    c.restore()


def bloom(x, y, r, color):
    for i in range(5):
        a = i * math.tau / 5
        oval(color, x+r*math.sin(a), y-r*math.cos(a), r*.8)
    oval(gold, x, y, r*.65)


def skyline(color, neon):
    for x in range(-10, 768, 28):
        y = rng.randrange(83, 163)
        path(color, (x, 224), (x, y), (x+30, y), (x+30, 224))
        for yy in range(y+7, 185, 11):
            for xx in range(x+4, x+26, 7):
                if rng.randrange(5) == 0:
                    path(neon, (xx, yy), (xx+2, yy), stroke=3)


def panorama(i, light, mid, front):
    c.save()
    c.rectangle(0, 0, 768, 224)
    c.clip()
    glow = cairo.RadialGradient(560, 148, 10, 560, 148, 390)
    for t, a in [(0, .8), (.5, .28), (1, 0)]:
        glow.add_color_stop_rgba(t, *(v/255 for v in bytes.fromhex(light)), a)
    c.save()
    c.translate(0, 95)
    c.scale(1, .34)
    paint(glow)
    c.paint()
    c.restore()
    for _ in range(38):
        x, y = rng.randrange(768), rng.randrange(18, 140)
        if i in (0, 6, 7, 8):
            star(x, y, rng.choice([1, 2, 3, 6]), white if i != 6 else light)
        elif i == 1:
            heart(x, y, rng.uniform(2, 7), light)
        elif i == 4:
            path(rng.choice([light, white, gold, 'ff5a71']), (x, y), (x+rng.randrange(-6, 7), y+7), stroke=3)
    if i == 2:
        for a in range(0, 360, 15):
            c.save()
            c.translate(570, 120)
            c.rotate(math.radians(a))
            path(gold, (0, 0), (95, -7), (95, 7), alpha=.43)
            c.restore()
    if i == 6:
        for y in range(45, 154, 24):
            for x in range(5, 768, 85):
                path(light, (x, y), (x+28, y), (x+41, y+13), (x+60, y+13), stroke=2, alpha=.62)
                oval(light, x+61, y+13, 3)
    oval(light, 570, 120, 66, alpha=.21)
    oval(light, 570, 120, 53, alpha=.35)
    oval(white, 570, 120, 43)
    if i in (0, 7):
        path(mid, (0, 116), (80, 62), (168, 125), (253, 80), (432, 152), (498, 110),
             (575, 149), (708, 76), (768, 111), (768, 224), (0, 224))
        for x in range(0, 780, 15):
            pine(x, 179, rng.randrange(25, 68), front)
        if i == 0:
            for x, y in [(80, 62), (253, 80), (708, 76)]:
                path(white, (x, y), (x+29, y+20), (x+6, y+13), (x, y+22), (x-6, y+14), (x-30, y+22))
        else:
            for x, y in [(515, 69), (555, 105), (591, 83)]:
                path(front, (x, y), (x-5, y-8), (x-20, y-6), (x-12, y), (x-5, y), (x, y+6),
                     (x+5, y), (x+12, y), (x+20, y-6), (x+5, y-8))
    elif i in (1, 6, 8):
        skyline(mid, light)
        if i == 8:
            for x in (94, 135, 394, 670):
                path(front, (x, 165), (x, 51), stroke=4)
                path(light, (x, 51), (x+38, 67), (x, 73))
                path(white, (x-35, 155), (x-5, 65), (x-5, 153))
    else:
        path(mid, (0, 139), (173, 21, 288, 180, 408, 133), (588, 67, 712, 184, 768, 93), (768, 224), (0, 224))
        if i == 4:
            for x in range(0, 768, 192):
                path(front, (x, 39), (x+70, 97, x+122, 97, x+192, 39), stroke=2)
                for k in range(1, 7):
                    tx, ty = x+27*k, 39+174*(27*k/192)*(1-27*k/192)
                    path([white, gold, light][k%3], (tx-10, ty), (tx, ty+19), (tx+10, ty))
        if i in (3, 5):
            for x in range(1, 768, 26):
                y = rng.randrange(87, 173)
                path(front, (x, y), (x-12, y+30, x+24, 180, x+10, 211), stroke=2)
                bloom(x, y, rng.randrange(3, 10), rng.choice([light, white, 'ff9ca3']))
    path(front, (0, 146), (130, 219, 224, 110, 343, 153), (506, 208, 618, 111, 768, 151), (768, 224), (0, 224))
    if i == 0:
        for x in (14, 52, 94, 243, 275, 653, 693, 741):
            pine(x, 195, rng.randint(87, 155), front)
    if i == 5:
        for x in range(12, 768, 73):
            y = rng.randrange(164, 196)
            oval(rng.choice([light, white, 'f38da5']), x, y, 9, 13)
            path(mid, (x-8, y), (x+8, y), stroke=3)
    if i == 6:
        for x in range(-330, 1160, 78):
            path(light, (384+(x-384)*.2, 173), (x, 224), stroke=1)
        for y in (173, 179, 192, 214):
            path(light, (0, y), (768, y), stroke=1)
    else:
        for j in range(3):
            y = 176+j*14
            path(light if j == 0 else mid, (0, y), (240, y+58, 366, y-61, 568, y),
                 (638, y+25, 697, y+20, 768, y-2), stroke=2, alpha=.8)
    c.restore()


def trinket(i):
    c.save()
    c.translate(768, 0)
    oval(ink, 64, 112, 48, 7, .42)
    if i == 0:  # снежный шар
        oval('97daff', 64, 54, 46)
        oval('447fc2', 64, 54, 41)
        for x, y in [(41, 46), (64, 26), (82, 38), (91, 56)]:
            star(x, y, 5)
        for x, h in [(46, 34), (66, 54), (85, 26)]:
            pine(x, 81, h, '124569')
            pine(x-3, 74, h*.76, '38afa9')
        oval(white, 64, 79, 32, 9)
        path(white, (30, 48), (33, 32, 46, 23, 54, 22), stroke=5)
        path('703e54', (33, 88), (95, 88), (105, 113), (23, 113))
        path(gold, (34, 96), (94, 96), stroke=6)
        star(65, 98, 11)
    elif i == 1:  # письмо
        c.translate(64, 66)
        c.rotate(-.16)
        path('d43d6a', (-49, -10), (0, -51), (49, -10), (49, 41), (-49, 41))
        path(white, (-39, 30), (-39, -31), (39, -31), (39, 30))
        heart(0, -12, 19, 'ff4167')
        path('ff9bae', (-49, -10), (0, 20), (49, -10), (49, 41), (-49, 41))
        path('ff6e81', (-49, 41), (0, 9), (49, 41))
        oval(gold, 0, 15, 9)
    elif i == 2:
        oval('a3d8d1', 64, 97, 60, 16)
        for j in range(4):
            y = 89-j*15
            oval('a6452c', 64, y+5, 47, 15)
            oval('ffb840', 64, y, 47, 15)
            oval('ed7026', 64, y-2, 42, 12)
        path('ae3a25', (25, 45), (67, 25, 109, 39, 106, 45), (104, 68),
             (99, 80, 90, 68, 93, 56), (74, 51, 91, 93, 75, 88), (65, 86, 80, 52, 52, 54))
        path('fff68a', (36, 36), (61, 25), (86, 35), (62, 46))
        path(gold, (36, 36), (62, 46), (86, 35), (86, 42), (62, 53), (36, 43))
    elif i == 3:
        for x, y in [(27, 38), (56, 20), (93, 31), (105, 61), (30, 68)]:
            path('76d2a4', (x, y), (65, 114), stroke=6)
            bloom(x, y, 11, 'ff7296' if x < 90 else white)
        path('8adfd4', (65, 103), (40, 118, 7, 86, 8, 77), (34, 79, 52, 91, 65, 103))
        path('36a892', (65, 103), (87, 100, 91, 83, 117, 78), (112, 111, 84, 111, 65, 103))
        bloom(62, 58, 14, 'ffca53')
        oval('c26a27', 62, 58, 8)
    elif i == 4:
        path('fc5479', (14, 111), (47, 17), (112, 93))
        path('ffcc57', (25, 78), (33, 58), (93, 71), (110, 93))
        path('80edcf', (38, 42), (46, 19), (67, 40))
        oval('ffc634', 47, 18, 12)
        for x, y in [(17, 47), (91, 25), (111, 50)]:
            star(x, y, 10)
        path('c685ff', (14, 111), (111, 93), stroke=10)
    elif i == 5:
        for x, y, angle, color in [(41, 68, -.3, '5cb3df'), (85, 74, .3, 'ff87a1')]:
            c.save()
            c.translate(x, y)
            c.rotate(angle)
            path(color, (0, -48), (31, -48, 48, 42, 0, 42), (-48, 42, -31, -48, 0, -48))
            for h in [-11, 12]:
                path(white, (-28, h), (-15, h-7), (0, h), (15, h-7), (28, h), stroke=5)
            star(0, -25, 8)
            oval(gold, 0, 24, 6)
            c.restore()
    elif i == 6:
        path('44cbaf', (86, 57), (129, 44, 122, 91, 88, 88), stroke=10)
        path('96fce1', (16, 43), (96, 43), (96, 92, 83, 109, 58, 109), (29, 109, 16, 93, 16, 43))
        oval(white, 56, 43, 40, 10)
        oval('693442', 56, 45, 33, 6)
        path(ink, (39, 65), (51, 75), (39, 85), stroke=6)
        path(ink, (60, 85), (74, 85), stroke=6)
        for x in (43, 64):
            path(white, (x, 30), (x+12, 21, x-12, 16, x, 6), stroke=5)
    elif i == 7:
        path('7cce85', (64, 41), (52, 15, 78, 13, 82, 17), stroke=11)
        for x, color, h in [(41, 'ed5421', 39), (88, 'eb552a', 39), (62, 'ff9126', 43)]:
            oval(color, x, 72, 32, h)
        for x in (42, 85):
            path(ink, (x-12, 69), (x, 49), (x+12, 69))
        path(ink, (29, 79), (48, 87), (48, 94), (55, 94), (55, 88), (98, 79), (85, 110, 44, 110, 29, 79))
        star(107, 28, 12, gold)
    else:
        path('4a72af', (23, 85), (31, 16, 31, 14, 67, 30), (109, 13, 94, 27, 108, 81))
        path(ink, (24, 84), (27, 60), (106, 58), (108, 80))
        path(gold, (26, 67), (107, 65), stroke=6)
        oval('25437c', 64, 86, 59, 18)
        path('93c7ff', (8, 86), (28, 66, 96, 62, 120, 86), stroke=5)
        path('ffb558', (82, 65), (90, 34, 102, 27, 114, 20), (115, 49, 102, 55, 82, 65))
    c.restore()


for index, (name, light, mid, front) in enumerate([
    ('snow', '93f5ff', '849ad9', '335b9b'), ('love', 'ff9cae', 'd75886', '76315f'),
    ('sun', 'ffbc46', 'f1833e', 'b94435'), ('spring', 'ffbbcf', 'f48198', '347f70'),
    ('party', '76ebc7', '6ebccc', '4856aa'), ('eggs', 'ffc3da', 'ac92dc', '417c97'),
    ('terminal', '4efac0', '168987', '23476a'), ('night', 'ff9a43', '9760bf', '512c70'),
    ('hat', 'ecb963', '6283b3', '233d72'),
]):
    rng = Random(index)
    sheet = cairo.ImageSurface(cairo.FORMAT_ARGB32, 896, 224)
    c = cairo.Context(sheet)
    c.set_line_cap(cairo.LINE_CAP_ROUND)
    c.set_line_join(cairo.LINE_JOIN_ROUND)
    panorama(index, light, mid, front)
    trinket(index)
    png = io.BytesIO()
    sheet.write_to_png(png)
    with Image.open(png) as image:
        image.quantize(128, Image.Quantize.LIBIMAGEQUANT, dither=Image.Dither.NONE).save(
            Path(__file__).with_name(name+'.png'), optimize=True)
