# Accounts and access

## The first account

**Every route needs a credential.** Give the first account a password from the
host's own shell before starting a server — there is no window in which an
unclaimed server sits on the network waiting to be claimed:

```sh
taiyaku library user promote <name>       # prompts for a password, twice
```

`promote` promotes the account the library already has rather than adding one,
so every note and reading position recorded before now belongs to it. In the
container, run it through `docker exec`, as [First
start](server.md#first-start) shows. Then, with the server running:

```sh
curl -u <name>:… http://127.0.0.1:8484/api/works
```

## API keys and OPDS

Point an OPDS reader at `http://<host>:8484/opds/v1.2/catalog`, which lists
every work, and every library's works twice: by the directories each library
holds, and by work, each work with a member under them listed with every
edition the grant allows. In the browser, About and the account screen show
this address, built from the origin the page was loaded from, with a Copy
address button only in a secure context (https, or localhost) that has the
Clipboard API.

Custom thumbnail links change when the edition's effective cover changes.
Unversioned thumbnail URLs remain usable.

Use your account name as the username and an API key as the password — a key
is shown once, because only its hash is stored:

```sh
taiyaku library key create <name> --name ipad
```

In the container, this and the other commands on this page run through `docker
exec`:

```sh
docker exec taiyaku taiyaku library key create <name> --name ipad
```

The account screen and `taiyaku library key list <name>` say when a key was last
used. That time is recorded at most once every fifteen minutes, so it can be
up to that far behind.

## Sharing some libraries

Share some libraries rather than all of them with a grant. **A grant is a
restriction**: a new account sees every library, so the FIRST grant is the one
that narrows it, not the one that widens it. Revoking its last grant leaves it
seeing no library, never every library. `every-library` (or "Every library" on
the Users screen) lifts the limit:

```sh
taiyaku library user grant-library alice Manga
taiyaku library user revoke-library alice Manga
taiyaku library user every-library alice
```

A restricted account sees only the editions with a file its granted libraries
show, and cannot read their pages either. An edition some of whose files its
libraries do not show is narrowed: the account is shown only the files its
libraries show, its pages numbered from 1, and Configuration → Split editions
lists each edition a library shows some of and not all for an administrator. A
work imported from a `taiyaku.json` sits under no library's directory, so it is
visible only to an unrestricted account. So is any other file recorded under
none: `grant-library` says how many there are, and `taiyaku library scan` puts
those it finds back under theirs.

## The Users screen

The Users screen, at `/config/users`, is a table of the accounts — Name, Role,
Libraries, Last seen — where a row opens that account's page, at its name
(`/config/users/<name>`) and beside the table on a wide screen, and an account
is made at `/config/new-account`, which opens beside the table on a wide
screen too, from a name, a password typed twice and a role. An account's page
holds its role, whether it may download, stream and write ComicInfo.xml into
archives, which libraries it may see — *Every library, including any added
later*, or *Only these* with a tick per library — and its open sessions and
its API keys, each revocable one at a time for the device that was lost. The
account this browser is signed in as is marked, and so is the session in front
of you, so revoking one is not a guess. The two things that would lock a
library out of its own administration are refused by the server, and the page
says why beside each control a rule holds: the last administrator who can log
in can be neither removed nor demoted, and nobody may demote themselves.
Resetting somebody's password ends every session they have and leaves their
API keys alone ([but not on a demo](#ordinary-accounts-on-a-demo)); resetting
your own is refused here and belongs to your account screen at `/account`,
which the refusal links to. A password change, whoever makes it, also refuses a
sign-in or another change that was still checking the old password, as a wrong
password is refused, and an API key still being created by a session it ends or
with the old password. It refuses in the same way a change on this screen that
such a session or the old password had asked for and that is not yet made:
making or removing an account, changing one, or revoking a session or a key. An
administrator demoted meanwhile is refused those changes too. Removing an
account states five counts and the name first, takes no work, edition or member
with it, and goes back to the table, which says the account was removed.

## Demo visitors

A server started with `--demo` ([A demo anyone can
open](server.md#a-demo-anyone-can-open)) makes a temporary account for anyone
who presses "Start reading". A visitor reads every library, with progress, read
marks, notes and library groups of their own that no other visitor sees. They
cannot download files, write ComicInfo.xml into archives, or have a password or
an API key, and their Account page has no password or API keys section and no
"Revoke" beside the browser they are signed in on. One save of theirs, such as
the notes of one volume, can hold 64 KiB. The browser they started in is the
only way in to the account.

The server deletes the account, with everything in it, when the visitor signs
out or a day after its last use. An account whose visitor saved nothing, not a
place, a read mark, a note, a reading direction or a group or order of the
libraries, goes an hour after its last use. The server checks at its start, once
an hour, and when a visitor comes and there is no room, so the deletion can come
an hour or so late.

Where there is no room for somebody new, an account can go sooner, with what was
saved in it: one that has been idle for 15 to 30 minutes or more. [A demo anyone
can open](server.md#a-demo-anyone-can-open) says whose. An ordinary account is
never deleted in any of these ways.

Of a visitor the server keeps the address they started from and the first 512
bytes of their browser's `User-Agent` until it deletes the account, and, for the
limit on visits, the address for up to an hour or so after they start; a
[backup](backups.md) made meanwhile keeps both for as long as you keep it.

On the web, a note that is not saved yet is kept in the browser, to be saved when
the book is next opened there. A visitor's unsaved notes go with the account: as
they sign out, or, where the server deleted the account or was started without
`--demo`, when that browser next asks the server for anything.

The Users screen leaves visitors out of its table and gives their number under
it, and `taiyaku library user list` does the same. `taiyaku library export`
does not name them among a work's other readers, and exports a visitor's notes
and place only where `--user` names that visitor.

## Ordinary accounts on a demo

On a server started with `--demo`, an ordinary account may be a login that
several people share, so what one of them could do to the others is left to an
administrator. Such an account cannot:

- change its password;
- see its API keys or revoke one;
- see or sign out any other browser it is signed in on.

The server refuses the changes and leaves the rest out of its lists, whatever
the request comes from, and the Account page leaves them out. The account can
still read, sign out the browser in front of it, and make an API key, which the
iOS app does as it signs in. The Account page says under the form that a key
made there is not listed and that only an administrator can revoke it. Whoever
has the login also shares its places, read marks, notes, reading directions and
library groups, and can change them for everyone. It downloads files where an
administrator lets it.

An administrator of a demo does all of it: changes their own password on the
Account page, and on the Users screen resets another account's, revokes its keys
and ends its sessions. Resetting an ordinary account's password there also
revokes all its API keys, and the screen says so beside the box. `taiyaku library
user password` does not know whether the server is a demo and leaves the keys, as
it always does: list them with `taiyaku library key list <name>` and revoke each
with `taiyaku library key revoke <name> <id>`.

## Split editions

The Split editions screen, at `/config/split-editions`, lists each edition
that a library shows some of and not all of, which an account granted that
library and not the others showing the rest is shown narrowed: for each
library, what an account granted it alone sees of the edition, and for each
file, its pages and the directories holding it, linked to their pages. Under
the list it says how to split one: give one of its directories its own edition
key (Edition key, on the directory's page), then scan that directory. Its
files move to the new key, and readers' places and notes on them go with the
files.

## Wrong passwords

When one account's wrong passwords, at a sign-in or as the current password
of a password change, reach 30 in one 15-minute window, from
however many addresses, taiyaku logs one warning naming it and the Users
screen marks it; nothing is locked, and each address, or an IPv6 client's /64,
and each address-and-name pair keeps its own allowance.
