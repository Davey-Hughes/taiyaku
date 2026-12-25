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
API keys alone; resetting your own is refused here and belongs to your account
screen at `/account`, which the refusal links to. A password change, whoever
makes it, also refuses a sign-in or another change that was still checking the
old password, as a wrong password is refused, and an API key still being
created by a session it ends or with the old password. It refuses in the same
way a change on this screen that such a session or the old password had asked
for and that is not yet made: making or removing an account, changing one, or
revoking a session or a key. An administrator demoted meanwhile is refused those
changes too. Removing an account states five counts and the name first, takes no
work, edition or member with it, and goes back to the table, which says the
account was removed.

## Split editions

The Split editions screen, at `/config/split-editions`, lists each edition
that a library shows some of and not all of, which an account granted that
library and not the others showing the rest is shown narrowed: for each
library, what an account granted it alone sees of the edition, and for each
file, its pages and the directories holding it, linked to their pages. Under
the list it says how to split one: give one of its directories its own edition
key (Edition key, on the directory's page), then scan that directory. Its
files move to the new key; readers' places and notes on them stay under the
old one.

## Wrong passwords

When one account's wrong passwords, at a sign-in or as the current password
of a password change, reach 30 in one 15-minute window, from
however many addresses, taiyaku logs one warning naming it and the Users
screen marks it; nothing is locked, and each address, or an IPv6 client's /64,
and each address-and-name pair keeps its own allowance.
