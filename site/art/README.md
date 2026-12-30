# The artwork

The page's hero shows one panel of a comic in a Japanese and an English edition.

- Title: 正チャンの其後 (*Sho-chan no Sonogo*, "What Sho-chan Did Next"), the last panel of page 6
- Writer: Shosei Oda (織田小星)
- Artist: Katsuichi Kabashima (樺島勝一), as 東風人
- Date: 1926
- Source: [the scan at Japan's National Diet Library](https://dl.ndl.go.jp/info:ndljp/pid/1717943), image 7 of 36

It is in the public domain, and the library marks it so: it was published in 1926, and Oda died in 1967 and Kabashima in 1965.

The Japanese edition is the lettering as printed. The English was translated and lettered for this site; it is not from a published translation. Its letters are drawn to look like the book's own, with a pen of the same width and brown.

| Who | Japanese | English |
| --- | --- | --- |
| Sho-chan | キレイナトコロダ | What a lovely place! |
| The squirrel | チイサイケレドナカナカハヤイ | He's little, but quick! |

## Files

- `shochan-1926-page-6.png`: the panel, 1000 x 1004.
- `letter.py`: draws the English edition from that crop. It repaints only the inside of the two balloons, so the outlines and tails are Kabashima's.
- `../assets/shochan-ja.webp` and `../assets/shochan-en.webp`: what the page serves.
- `link-preview.html`: the picture that messaging apps show for a shared link, laid out from the site's own style sheet, fonts and pictures.
- `../assets/link-preview.jpg`: that picture as served, 1200 x 630.

## Remaking them

The script needs Python with NumPy and Pillow, and ImageMagick does the rest. These pictures were made with Python 3.14.10, NumPy 2.6.0 and Pillow 13.0.0. In `site/`:

```sh
python3 art/letter.py <out>/shochan-en.png
magick art/shochan-1926-page-6.png <out>/shochan-ja.png
for edition in ja en; do
  magick <out>/shochan-$edition.png -strip -define webp:method=1 \
    -define webp:segments=1 -quality 66 assets/shochan-$edition.webp
done
```

The page swaps the two pictures in place, so encode both with the same options: any other difference between them shows as a flicker. Keep `webp:method=1` and `webp:segments=1`: without them the files are smaller, but a changed balloon alters the compression of the picture around it.

The link preview is a screenshot of its page, so make it again after a change to the wordmark, the headline or either picture. With Playwright's Chromium and a Japanese system font installed:

```sh
playwright screenshot --viewport-size=1200,630 \
  "file://$PWD/art/link-preview.html" <out>/link-preview.png
magick <out>/link-preview.png -strip -quality 85 assets/link-preview.jpg
```

The crop itself came from the library's image service:

```sh
curl -o region.jpg \
  "https://dl.ndl.go.jp/api/iiif/1717943/R0000007/pct:53.5,53,25,38/full/0/default.jpg"
magick region.jpg -crop 1552x1558+38+56 +repage -resize '1000x1004!' -strip \
  art/shochan-1926-page-6.png
```
