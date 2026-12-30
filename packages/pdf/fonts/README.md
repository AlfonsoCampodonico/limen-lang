# Noto Sans

Noto Sans 2.015 (`OFL.txt`), from
`raw.githubusercontent.com/notofonts/notofonts.github.io/main/fonts/NotoSans/unhinted/ttf`, with fewer
characters. Each of the four files was made with fonttools:

```sh
pyftsubset NotoSans-Regular.ttf --no-hinting --layout-features=kern,mark,mkmk,liga,ccmp \
  --name-IDs=0,1,2,3,4,5,6,13,14 --drop-tables+=DSIG,STAT,gasp \
  --unicodes=U+20-7E,U+A0-24F,U+2B0-2FF,U+300-36F,U+370-3FF,U+400-52F,U+1AB0-1ABF,U+1E00-1EFF,U+1F00-1FFF,U+2000-206F,U+2070-209F,U+20A0-20C0,U+2100-214F,U+2150-218F,U+2190-2199,U+2200-22FF,U+25A0-25FF,U+2C60-2C7F,U+2DE0-2DFF,U+A640-A69F,U+A720-A7FF,U+FB00-FB06,U+FFFD
```

The fonts in `../testdata` are Noto Naskh Arabic, Noto Sans Hebrew, Noto Sans Thai (the Noto Project
Authors) and Noto Sans JP (Adobe), each with the letters of a few words, under the same licence.
