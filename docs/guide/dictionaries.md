# Dictionaries

In the web app's book reader you can tap a word, or select one, and read what it
means in English. For that the server needs a dictionary for the book's language.
None comes with taiyaku: you make each one from a file of English Wiktionary's
entries. Words are looked up on your own server and sent nowhere else.

## Getting the entries

[kaikki.org](https://kaikki.org/dictionary/) publishes English Wiktionary as
files of JSON lines, one for each language. Open a language's page, such as
[Japanese](https://kaikki.org/dictionary/Japanese/index.html), and download the
file it offers of all the language's entries, here
`kaikki.org-dictionary-Japanese.jsonl` (370 MB).

kaikki.org marks these files as due to be removed. When a language's file is
gone, take `raw-wiktextract-data.jsonl.gz` from its [raw data
page](https://kaikki.org/dictionary/rawdata.html), which holds every language in
about 3 GB, and pick out the one you want with [jq](https://jqlang.org), by its
code:

```sh
gunzip -c raw-wiktextract-data.jsonl.gz | jq -c 'select(.lang_code == "ja")' > ja.jsonl
```

## Importing them

Name the language by its two- or three-letter code, the one the book's own
language tag starts with: `ja`, `ko`, `es`, `ru`. With the container running,
hand it the file:

```sh
docker exec -i taiyaku taiyaku dictionary import ja /dev/stdin \
  --dir /config/taiyaku/dictionaries < kaikki.org-dictionary-Japanese.jsonl
```

It ends with a line such as `wrote /config/taiyaku/dictionaries/ja.db: 143973
entries, 950609 forms, 0 lines passed over`. The Japanese dictionary takes 68 MB,
and the downloaded file is not needed after this. The server needs no restart.

Outside a container, give the command the file's name, and start the server with
the directory you wrote to:

```sh
taiyaku dictionary import ja kaikki.org-dictionary-Japanese.jsonl --dir ~/dictionaries
taiyaku serve --dictionaries ~/dictionaries
```

`TAIYAKU_DICTIONARIES` names the same directory, and `--dictionaries` wins over
it. The image sets it to `/config/taiyaku/dictionaries`, and starts as usual
while that directory does not exist. With neither set, the server has no
dictionary.

To bring a dictionary up to date, import a newer file over it. To remove one,
delete its `.db` file. `taiyaku library backup` leaves dictionaries out, since
they can be made again.

## Looking up a word

1. Open a book in the language.
2. Press `l`, or choose **Look up words** in the reader's bar, and tap a word.
   Or select a word and choose **Look up**.
3. A panel shows the word as the dictionary lists it, its part of speech and its
   meanings.

If the panel shows something else:

- *This server has no dictionary for ja.* The server found no `ja.db` in its
  directory. Check the path the import printed against the directory the server
  was given.
- *Not in the dictionary.* The dictionary is there and has no entry for that
  word.

A tap in a Japanese book looks up the longest word that starts at the character
you tap, so tap a word's first character. A tap in a Chinese book looks up a whole
run of characters, which is seldom a word: select the word instead.
