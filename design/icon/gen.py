import random
random.seed(3)
S=1024
def pebbles(op):
    out=[]
    for _ in range(2600):
        x=random.uniform(0,S); y=random.uniform(0,S); r=random.uniform(3,6)
        out.append(f'<circle cx="{x:.0f}" cy="{y:.0f}" r="{r:.1f}" fill="#7a2e00" opacity="{op}"/>')
    return ''.join(out)
def ball_bg(seam="#1b120c", w=26, op=0.18):
    return f'''
<defs>
 <radialGradient id="g" cx="35%" cy="30%" r="85%">
  <stop offset="0" stop-color="#ffa24a"/><stop offset="0.55" stop-color="#f07a1c"/><stop offset="1" stop-color="#b9500c"/>
 </radialGradient>
 <radialGradient id="shade" cx="50%" cy="50%" r="50%"><stop offset="0" stop-color="#000" stop-opacity="0.35"/><stop offset="1" stop-color="#000" stop-opacity="0"/></radialGradient>
</defs>
<rect width="{S}" height="{S}" fill="url(#g)"/>
{pebbles(op)}
<g fill="none" stroke="{seam}" stroke-width="{w}" stroke-linecap="round">
 <line x1="512" y1="-20" x2="512" y2="1044"/>
 <line x1="-20" y1="512" x2="1044" y2="512"/>
 <path d="M 170 -20 C 330 250 330 774 170 1044"/>
 <path d="M 854 -20 C 694 250 694 774 854 1044"/>
</g>'''
def gimbal(body="#ffffff", lens_dark="#10141c", accent="#ff7a1a", scale=1.0, cx=512, cy=520):
    # handle, motor arm, phone holder with big lens
    t=f'translate({cx},{cy}) scale({scale})'
    return f'''<g transform="{t}">
 <rect x="-46" y="70" width="92" height="300" rx="46" fill="{body}"/>
 <circle cx="0" cy="60" r="62" fill="{body}"/>
 <path d="M 0 40 L 0 -40 L 200 -40" fill="none" stroke="{body}" stroke-width="56" stroke-linecap="round" stroke-linejoin="round"/>
 <circle cx="200" cy="-40" r="52" fill="{body}"/>
 <rect x="-250" y="-250" width="420" height="250" rx="40" fill="{body}"/>
 <circle cx="-40" cy="-125" r="98" fill="{lens_dark}"/>
 <circle cx="-40" cy="-125" r="70" fill="none" stroke="#3a4458" stroke-width="12"/>
 <circle cx="-40" cy="-125" r="34" fill="{accent}"/>
 <circle cx="-62" cy="-150" r="14" fill="#ffffff" opacity="0.8"/>
</g>'''
A=f'<svg xmlns="http://www.w3.org/2000/svg" width="{S}" height="{S}">{ball_bg()}<g filter="none"><circle cx="512" cy="512" r="0"/></g>' \
  f'<ellipse cx="512" cy="905" rx="200" ry="30" fill="#000" opacity="0.25"/>{gimbal(scale=1.0, cx=560, cy=540)}</svg>'
B=f'''<svg xmlns="http://www.w3.org/2000/svg" width="{S}" height="{S}">{ball_bg()}
<circle cx="512" cy="512" r="360" fill="#121826"/>
<circle cx="512" cy="512" r="360" fill="none" stroke="#ffd2a8" stroke-width="10" opacity="0.6"/>
{gimbal(scale=0.78, cx=545, cy=505)}</svg>'''
# C: big lens with gimbal arms as frame
C=f'''<svg xmlns="http://www.w3.org/2000/svg" width="{S}" height="{S}">{ball_bg(op=0.14)}
<g>
 <rect x="452" y="760" width="120" height="300" rx="60" fill="#121826"/>
 <path d="M 512 770 L 512 700 M 200 512 L 200 700 L 824 700 L 824 512" fill="none" stroke="#121826" stroke-width="64" stroke-linecap="round" stroke-linejoin="round"/>
 <circle cx="200" cy="512" r="58" fill="#121826"/><circle cx="824" cy="512" r="58" fill="#121826"/>
 <circle cx="512" cy="470" r="250" fill="#121826"/>
 <circle cx="512" cy="470" r="200" fill="#1d2536" stroke="#ffffff" stroke-width="14"/>
 <circle cx="512" cy="470" r="135" fill="#0a0d14" stroke="#3a4458" stroke-width="14"/>
 <circle cx="512" cy="470" r="62" fill="#ff7a1a"/>
 <circle cx="470" cy="425" r="26" fill="#fff" opacity="0.85"/>
</g></svg>'''
for n,s in [('A',A),('B',B),('C',C)]: open(f'icon{n}.svg','w').write(s)
