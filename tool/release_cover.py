#!/usr/bin/env python3
"""Из корня проекта: python3 tool/release_cover.py. Нужны Pillow, JetBrains Mono и Fantasque Sans Mono."""
import argparse
import math
import random
import re
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parents[1]
FONTS = Path.home() / '.local/share/fonts'
TITLE = FONTS / 'FantasqueSansMono/FantasqueSansMNerdFontMono-Bold.ttf'
BOLD = FONTS / 'JetBrainsMonoNerd/JetBrainsMonoNerdFontMono-Bold.ttf'
REGULAR = FONTS / 'JetBrainsMonoNerd/JetBrainsMonoNerdFontMono-Regular.ttf'
VERSION = re.search(r"const appNumber = '([^']+)'", (ROOT / 'app/lib/version.dart').read_text()).group(1)
SCALE = 2
INK = '#171d30'
PAPER = '#e5dbe2'


def coords(*values):
    return tuple(round(v * SCALE) for v in values)


def font(path, size):
    return ImageFont.truetype(path, size * SCALE)


def circle(draw, x, y, radius, color):
    draw.ellipse(coords(x-radius, y-radius, x+radius, y+radius), color)


def screw(draw, x, y, angle):
    for radius, color in [(11, '#484858'), (10, '#1b1c2a'), (8, INK), (7, '#c2bfb4')]:
        circle(draw, x, y, radius, color)
    for direction in (angle, angle + math.pi/2):
        dx, dy = 4.7 * math.cos(direction), 4.7 * math.sin(direction)
        draw.line(coords(x-dx, y-dy, x+dx, y+dy), INK, 2*SCALE)


def reel(draw, x, y, phase):
    for radius, color in [(56, '#10121e'), (51, '#636473'), (48, '#262735'),
                          (44, '#9295ab'), (40, '#b8af9e'), (38, '#b9b8cb'), (29, '#141729')]:
        circle(draw, x, y, radius, color)
    for i in range(6):
        a = phase + i*math.pi/3
        dx, dy = math.cos(a), math.sin(a)
        draw.line(coords(x+21*dx, y+21*dy, x+31*dx, y+31*dy), '#b9b8cb', 9*SCALE)
        circle(draw, x+34*dx, y+34*dy, 2.2, '#8f8580')


def cassette():
    tape = Image.new('RGBA', coords(800, 510))
    d = ImageDraw.Draw(tape)
    for inset, color in [(0, '#0b0d1b'), (2, '#343346'), (5, '#444258'), (8, '#232538')]:
        d.rounded_rectangle(coords(inset, inset, 799-inset, 507-inset), 20*SCALE, color)
    for x in (10, 760):
        for y in range(51, 454, 5):
            d.line(coords(x, y, x+29, y), '#14162a', 2*SCALE)
            d.line(coords(x, y+2, x+29, y+2), '#39394e', SCALE)
    d.rounded_rectangle(coords(43, 29, 757, 393), 26*SCALE, '#121324')
    d.rounded_rectangle(coords(46, 32, 754, 391), 24*SCALE, INK)
    d.rounded_rectangle(coords(50, 36, 750, 387), 20*SCALE, PAPER)

    # Четыре полосы на бумаге загибаются вверх по правому краю.
    for i, color in enumerate(('#73a3d8', '#8274d8', '#d47688', '#f7b685')):
        radius = 70 + 22*i
        path = [coords(50, 132+radius)]
        for step in range(91):
            angle = math.radians(90-step)
            path.append(coords(590+radius*math.cos(angle), 132+radius*math.sin(angle)))
        path.append(coords(590+radius, 37))
        d.line(path, color, 22*SCALE, joint='curve')

    for y in (105, 149):
        d.line(coords(185, y, 605, y), '#a5a1b4', 2*SCALE)
    # Печатная звёздочка серии «Искра».
    points = []
    for i in range(24):
        a = i * math.pi/12
        r = 11 if i%2 else (48 if i%6 == 0 else 32)
        points.append(coords(122 + r*math.cos(a), 108 + r*math.sin(a)))
    d.polygon(points, '#dc6257')

    d.rounded_rectangle(coords(151, 181, 649, 319), 69*SCALE, PAPER)
    d.rounded_rectangle(coords(156, 186, 644, 314), 64*SCALE, INK)
    d.rounded_rectangle(coords(299, 203, 501, 297), 10*SCALE, '#080d1a')
    window = Image.new('RGB', coords(192, 84), '#85899a')
    glass = ImageDraw.Draw(window)
    for center, radius in [(-76, 158), (268, 118)]:
        circle(glass, center, 42, radius, '#16131b')
        for r in range(radius-2, 75, -4):
            glass.ellipse(coords(center-r, 42-r, center+r, 42+r), outline='#392e32', width=SCALE)
    tape.paste(window, coords(304, 208))
    for x in range(320, 481, 10):
        d.line(coords(x, 281, x, 281-(14 if x%40==0 else 7)), PAPER, SCALE)
    reel(d, 227, 250, .25)
    reel(d, 573, 250, -.18)
    d.line(coords(78, 332, 722, 332), INK, 2*SCALE)
    d.line([coords(78+i, 360 + 9*math.sin((i-26)*.14)) for i in range(53)], '#8274d8', 5*SCALE)
    d.text(coords(145, 370), 'Перелив', font=font(BOLD, 32), anchor='ls', fill=INK)
    d.rounded_rectangle(coords(654, 340, 722, 379), 5*SCALE, INK)
    d.text(coords(688, 359), 'A', font=font(BOLD, 31), anchor='mm', fill=PAPER)
    for i in range(4):
        d.polygon([coords(550+22*i, 373), coords(566+22*i, 345), coords(578+22*i, 345),
                   coords(562+22*i, 373)], ('#73a3d8', '#8274d8', '#d47688', '#f7b685')[i])

    # Нижний скос корпуса и отверстия под валы кассетной деки.
    for offset, color in [(0, '#131420'), (3, '#4e4c62'), (6, '#313248')]:
        d.polygon([coords(153+offset, 505), coords(176+offset, 401+offset),
                   coords(624-offset, 401+offset), coords(647-offset, 505)], color)
    for x in (215, 287, 513, 585):
        y = 457 if x in (287, 513) else 473
        circle(d, x, y, 17, '#53536d')
        circle(d, x, y-2, 16, '#202134')
        circle(d, x, y-3, 13, INK)
    for x, y in [(26, 26), (774, 26), (26, 482), (774, 482), (400, 433)]:
        screw(d, x, y, x+y)
    return tape.resize(coords(540, 344), Image.Resampling.LANCZOS).rotate(-10, Image.Resampling.BICUBIC, expand=True)


def fabric(height):
    rng = random.Random(VERSION)
    image = Image.new('RGB', coords(1280, height), '#1b2342')
    d = ImageDraw.Draw(image)
    # Саржевое плетение. В каждом ряду нити сдвигаются на один шаг.
    for y in range(0, height, 2):
        for x in range(y % 6 - 6, 1280, 6):
            tone = rng.randint(-5, 6)
            d.line(coords(x, y, x+3, y), (39+tone, 48+tone, 83+tone), SCALE)
            d.line(coords(x+4, y, x+4, y+1), (18, 26, 51), SCALE)
    shade = Image.new('L', image.size)
    ImageDraw.Draw(shade).ellipse(coords(-260, -300, 760, 380), 150)
    image.paste('#0e142c', (0, 0), shade.filter(ImageFilter.GaussianBlur(70*SCALE)))
    return image


def place(image, item, cx, cy, drop, blur):
    x, y = coords(cx, cy)
    origin = (x - item.width//2, y - item.height//2)
    mask = Image.new('L', image.size)
    mask.paste(item.getchannel('A'), (origin[0]-drop*SCALE, origin[1]+drop*SCALE))
    shadow = mask.filter(ImageFilter.GaussianBlur(blur*SCALE))
    image.paste('#080c1c', (0, 0), shadow.point(lambda v: v*170//255))
    image.paste(item, origin, item.getchannel('A'))


def earbud(angle, side):
    bud = Image.new('RGBA', coords(96, 182))
    d = ImageDraw.Draw(bud)
    d.rounded_rectangle(coords(38, 94, 58, 181), 8*SCALE, '#a2a3bd')
    d.rounded_rectangle(coords(33, 42, 63, 161), 12*SCALE, '#d6d5e6')
    d.rounded_rectangle(coords(36, 76, 41, 154), 2*SCALE, '#b6b5ce')
    d.text(coords(49, 126), side, font=font(BOLD, 15), anchor='mm', fill='#797891')
    circle(d, 48, 47, 45, '#a8a9c2')
    circle(d, 49, 43, 42, '#dad9e8')
    d.ellipse(coords(19, 16, 79, 63), '#88899f')
    d.ellipse(coords(21, 17, 77, 59), '#272a42')
    for x in range(-24, 25, 6):
        for y in range(-18, 19, 6):
            if (x/26)**2 + (y/19)**2 < 1:
                circle(d, 49+x, 38+y, 1.4, '#595d7a')
    d.rounded_rectangle(coords(38, 69, 60, 75), 3*SCALE, '#4b4d69')
    return bud.rotate(angle, Image.Resampling.BICUBIC, expand=True)


def cord(d, start, curves, color, width):
    path = []
    for c1, c2, end in curves:
        for i in range(101):
            t = i/100
            u = 1-t
            path.append(coords(*(u**3*a + 3*u*u*t*b + 3*u*t*t*c + t**3*e
                                 for a, b, c, e in zip(start, c1, c2, end))))
        start = end
    d.line(path, color, width*SCALE, joint='curve')


def cover(height, tape):
    image = fabric(height)
    cables = Image.new('RGBA', image.size)
    d = ImageDraw.Draw(cables)
    # От каждого вкладыша провод идёт к общей развилке у края коврика.
    split = (135, height-56)
    buds = [(289, height-233, -38, 'L'), (468, height-171, -65, 'R')]
    for (x, y, angle, side), bend in zip(buds, (90, 280)):
        a = math.radians(angle)
        start = (x+83*math.sin(a), y+83*math.cos(a))
        cord(d, start, [((start[0]-72, start[1]+50), (bend, height-154), split)], '#9498b7', 7)
    cord(d, split, [((100, height+12), (41, height-85), (-20, height-7))], '#9498b7', 10)
    d.rounded_rectangle(coords(119, height-66, 146, height-35), 10*SCALE, '#c2c3da')
    place(image, cables, 640, height/2, 5, 5)
    for x, y, angle, side in buds:
        place(image, earbud(angle, side), x, y, 9, 9)
    place(image, tape, 897, height*.535, 16, 15)

    # Свет настольной лампы справа сверху.
    glow = Image.new('L', image.size)
    light = ImageDraw.Draw(glow)
    for r in range(1152, 0, -4):
        circle(light, 998, -height*.15, r, int(83*(1-r/1152)**1.8))
    image.paste('#e8a082', (0, 0), glow)
    d = ImageDraw.Draw(image)
    y = 60*SCALE
    for label, face, color in [('Перелив', font(BOLD, 34), '#e2e2f2'),
                               ('Искра', font(TITLE, 124), '#ffffff'),
                               (VERSION, font(REGULAR, 44), '#fad0a0')]:
        _, top, _, bottom = face.getbbox(label)
        d.text((88*SCALE, y-top), label, font=face, fill=color)
        y += bottom-top+16*SCALE
    d.text(coords(1250, height-22), 'Собрано задолго до рассвета', font=font(REGULAR, 20),
           anchor='rs', fill='#5c6082')
    return image.resize((1280, height), Image.Resampling.LANCZOS)


def blik_cover(height):
    image = fabric(height)
    record = Image.new('RGBA', coords(530, 530))
    d = ImageDraw.Draw(record)
    for radius, color in [(264, '#111422'), (261, '#737d96'), (258, '#222639'),
                          (253, '#1b2032'), (250, '#292f43'), (245, '#171d2d')]:
        circle(d, 265, 265, radius, color)
    for radius in range(84, 247, 3):
        tone = '#3a4259' if radius % 9 == 0 else '#272e43'
        d.ellipse(coords(265-radius, 265-radius, 265+radius, 265+radius),
                  outline=tone, width=SCALE)

    # Внутренние и наружные дорожки уводят отражение под разными углами.
    colors = ('#ada8f9', '#77b0ee', '#8dd8de', '#b8e3cc', '#ffe6ad', '#f7a8a6', '#cb8ed2')
    colors = [tuple(int(color[i:i+2],16) for i in (1,3,5)) for color in colors]
    sheen = Image.new('RGBA', record.size)
    light = ImageDraw.Draw(sheen)
    for radius in range(78, 253):
        depth = (radius-78)/175
        bounds = coords(265-radius, 265-radius, 265+radius, 265+radius)
        for side, strength in ((-9, 176), (155, 103)):
            center = side - 48*depth**1.65 + 8*math.sin(depth*math.pi)
            width = 24 + 14*depth
            for step in range(32):
                position = step/31
                offset = position*(len(colors)-1)
                first = min(int(offset),len(colors)-2)
                fraction = offset-first
                color = tuple(round(a+(b-a)*fraction) for a,b in zip(colors[first],colors[first+1]))
                alpha = int(strength*math.sin(math.pi*position)**.7*(1-.45*depth))
                start = center + width*(position-.5)
                light.arc(bounds, start, start+width/27, fill=(*color,alpha), width=2*SCALE)
    glow = sheen.filter(ImageFilter.GaussianBlur(12*SCALE))
    record.alpha_composite(glow)
    record.alpha_composite(sheen.filter(ImageFilter.GaussianBlur(1.2*SCALE)))

    d = ImageDraw.Draw(record)
    for radius, color in [(77, '#707d99'), (75, '#333e5a'), (69, '#384561'),
                          (28, '#7787a7'), (25, '#2b354f')]:
        circle(d, 265, 265, radius, color)
    d.line([coords(236+x, 265+6*math.sin(x*.15)) for x in range(59)],
           '#dae5ff', width=3*SCALE)
    circle(d, 265, 289, 3, '#121727')
    place(image, record, 929, height/2, 12, 16)

    d = ImageDraw.Draw(image)
    d.text(coords(88, 125), 'Перелив', font=font(BOLD, 34), fill='#e2e2f2')
    d.text(coords(79, 169), 'Блик', font=font(TITLE, 154), fill='#ffffff')
    d.text(coords(88, 346), '0.2.0', font=font(REGULAR, 48), fill='#b9ccf0')
    d.text(coords(88, height-39), 'Собрано задолго до рассвета', font=font(REGULAR, 20),
           anchor='ls', fill='#a1a8c4')
    return image.resize((1280, height), Image.Resampling.LANCZOS)


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('--blik', action='store_true')
    args = parser.parse_args()
    output = ROOT / 'docs/releases'
    output.mkdir(exist_ok=True)
    if args.blik:
        blik_cover(640).save(output / 'blik-0.2.0-1280x640.png', optimize=True)
    else:
        tape = cassette()
        for height in (640, 720):
            cover(height, tape).save(output / f'iskra-{VERSION}-1280x{height}.png', optimize=True)
