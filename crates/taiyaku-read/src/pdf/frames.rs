//! The hello line and the frames a PDF helper and the server exchange
//! (O862). After the hello, each frame is a `u32` length N, little-endian,
//! then N bytes: a tag byte and its body. Integers are little-endian.

use std::io::{self, Read, Write};
use std::os::unix::ffi::OsStrExt as _;
use std::path::PathBuf;

use crate::MemberLayout;
use crate::index_cache::FileStamp;

/// The most bytes a frame holds, its tag included. A length past it is
/// refused rather than allocated, so a stream out of step cannot ask for
/// gigabytes.
pub(crate) const MAX_FRAME: u32 = 64 * 1024 * 1024;

/// The hello's first word, which tells a helper of another build from a
/// program that prints something else first.
pub(crate) const HELLO_NAME: &str = "taiyaku-pdf-helper";

/// The line a helper writes before any frame. It names the reader
/// signature, so a server refuses a helper that draws otherwise rather than
/// serve its pixels. The version is the workspace's, the same in every
/// build, so it tells no two builds apart: the server's helper is the same
/// build because it runs the server's own file (`HelperCommand::shipped`).
pub(crate) fn hello() -> String {
    format!(
        "{HELLO_NAME} {} {}\n",
        env!("CARGO_PKG_VERSION"),
        super::signature()
    )
}

/// What the server asks of a helper: the open first, then one job at a time.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Request {
    /// Open the file at `path` if it is still the file stamped `stamp`,
    /// held to `memory_limit` bytes (0: no limit); and, once a job leaves
    /// less than half of `drawing_allowance` under that limit, exit after
    /// its reply, so the next job has a fresh helper.
    Open {
        memory_limit: u64,
        drawing_allowance: u64,
        stamp: FileStamp,
        path: PathBuf,
    },
    /// Draw page `index`, from 0.
    Page(u32),
    /// Measure the height page `index`, from 0, is served at.
    Height(u32),
    /// Read the file's layout.
    Layout,
}

/// Why a helper did not open its file.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotOpened {
    Password,
    Unreadable,
    NoPages,
    /// The path names another file than the one the server stamped.
    Changed,
}

/// What a helper answers, one reply to each request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Reply {
    /// The file opened, with its page count.
    Opened(u32),
    /// The file did not open, with the sentence a reader is told.
    NotOpened(NotOpened, String),
    /// The page's JPEG.
    Drawn(Vec<u8>),
    /// The page's own refusal sentence.
    Refused(String),
    /// The page's served height, or `None` where it cannot be read.
    Height(Option<u32>),
    /// The file's layout.
    Layout(MemberLayout),
}

impl NotOpened {
    fn code(self) -> u8 {
        match self {
            Self::Password => 1,
            Self::Unreadable => 2,
            Self::NoPages => 3,
            Self::Changed => 4,
        }
    }

    fn from_code(code: u8) -> Option<Self> {
        match code {
            1 => Some(Self::Password),
            2 => Some(Self::Unreadable),
            3 => Some(Self::NoPages),
            4 => Some(Self::Changed),
            _ => None,
        }
    }
}

/// Writes `request` as one frame, flushed.
pub(crate) fn write_request(out: &mut impl Write, request: &Request) -> io::Result<()> {
    match request {
        Request::Open {
            memory_limit,
            drawing_allowance,
            stamp,
            path,
        } => {
            let stamp = stamp.to_bytes();
            let stamp_len = u32::try_from(stamp.len()).map_err(|_| invalid("a stamp too long"))?;
            write_frame(
                out,
                b'O',
                &[
                    &memory_limit.to_le_bytes(),
                    &drawing_allowance.to_le_bytes(),
                    &stamp_len.to_le_bytes(),
                    &stamp,
                    path.as_os_str().as_bytes(),
                ],
            )
        }
        Request::Page(index) => write_frame(out, b'P', &[&index.to_le_bytes()]),
        Request::Height(index) => write_frame(out, b'H', &[&index.to_le_bytes()]),
        Request::Layout => write_frame(out, b'L', &[]),
    }
}

/// Writes `reply` as one frame, flushed.
pub(crate) fn write_reply(out: &mut impl Write, reply: &Reply) -> io::Result<()> {
    match reply {
        Reply::Opened(count) => write_frame(out, b'C', &[&count.to_le_bytes()]),
        Reply::NotOpened(kind, sentence) => {
            write_frame(out, b'N', &[&[kind.code()], sentence.as_bytes()])
        }
        Reply::Drawn(jpeg) => write_frame(out, b'J', &[jpeg]),
        Reply::Refused(sentence) => write_frame(out, b'R', &[sentence.as_bytes()]),
        Reply::Height(height) => write_frame(
            out,
            b'Y',
            &[
                &[u8::from(height.is_some())],
                &height.unwrap_or(0).to_le_bytes(),
            ],
        ),
        Reply::Layout(layout) => {
            let boxes: Vec<u8> = layout
                .page_boxes
                .iter()
                .flat_map(|&(width, height)| [width.to_le_bytes(), height.to_le_bytes()])
                .flatten()
                .collect();
            write_frame(
                out,
                b'L',
                &[&[u8::from(layout.declares_right_to_left)], &boxes],
            )
        }
    }
}

/// The next request, or `None` where the stream ends between frames.
pub(crate) fn read_request(input: &mut impl Read) -> io::Result<Option<Request>> {
    let Some((tag, body)) = read_frame(input)? else {
        return Ok(None);
    };
    let mut body = Body(&body);
    let request = match tag {
        b'O' => {
            let memory_limit = u64::from_le_bytes(body.array()?);
            let drawing_allowance = u64::from_le_bytes(body.array()?);
            let stamp_len = u32::from_le_bytes(body.array()?);
            let stamp = FileStamp::from_bytes(body.take(stamp_len as usize)?)
                .ok_or_else(|| invalid("a stamp that does not read"))?;
            let path = PathBuf::from(std::ffi::OsStr::from_bytes(body.rest()));
            Request::Open {
                memory_limit,
                drawing_allowance,
                stamp,
                path,
            }
        }
        b'P' => Request::Page(u32::from_le_bytes(body.array()?)),
        b'H' => Request::Height(u32::from_le_bytes(body.array()?)),
        b'L' => Request::Layout,
        _ => return Err(unknown(tag)),
    };
    body.end()?;
    Ok(Some(request))
}

/// The next reply, or `None` where the stream ends between frames.
pub(crate) fn read_reply(input: &mut impl Read) -> io::Result<Option<Reply>> {
    let Some((tag, body)) = read_frame(input)? else {
        return Ok(None);
    };
    if tag == b'J' {
        return Ok(Some(Reply::Drawn(body)));
    }
    let mut body = Body(&body);
    let reply = match tag {
        b'C' => Reply::Opened(u32::from_le_bytes(body.array()?)),
        b'N' => {
            let [code] = body.array()?;
            let kind = NotOpened::from_code(code)
                .ok_or_else(|| invalid(&format!("no kind of failed open {code}")))?;
            Reply::NotOpened(kind, body.text()?)
        }
        b'R' => Reply::Refused(body.text()?),
        b'Y' => {
            let [some] = body.array()?;
            let height = u32::from_le_bytes(body.array()?);
            match some {
                0 => Reply::Height(None),
                1 => Reply::Height(Some(height)),
                _ => return Err(invalid("a height neither there nor not")),
            }
        }
        b'L' => {
            let declares_right_to_left = match body.array()? {
                [0] => false,
                [1] => true,
                _ => return Err(invalid("a direction neither right to left nor not")),
            };
            let (boxes, cut) = body.rest().as_chunks::<8>();
            if !cut.is_empty() {
                return Err(invalid("a page's box cut short"));
            }
            let page_boxes = boxes
                .iter()
                .map(|&[w0, w1, w2, w3, h0, h1, h2, h3]| {
                    (
                        u32::from_le_bytes([w0, w1, w2, w3]),
                        u32::from_le_bytes([h0, h1, h2, h3]),
                    )
                })
                .collect();
            Reply::Layout(MemberLayout {
                declares_right_to_left,
                page_boxes,
            })
        }
        _ => return Err(unknown(tag)),
    };
    body.end()?;
    Ok(Some(reply))
}

/// Writes one frame of `tag` and `parts`, or nothing where it would hold
/// more than [`MAX_FRAME`].
fn write_frame(out: &mut impl Write, tag: u8, parts: &[&[u8]]) -> io::Result<()> {
    let length = 1 + parts.iter().map(|part| part.len()).sum::<usize>();
    let length = u32::try_from(length)
        .ok()
        .filter(|&length| length <= MAX_FRAME)
        .ok_or_else(|| invalid(&format!("a frame of {length} bytes, past {MAX_FRAME}")))?;
    out.write_all(&length.to_le_bytes())?;
    out.write_all(&[tag])?;
    for part in parts {
        out.write_all(part)?;
    }
    out.flush()
}

/// The next frame's tag and body, or `None` where the stream ends before
/// one starts. A stream that ends inside a frame is an error.
fn read_frame(input: &mut impl Read) -> io::Result<Option<(u8, Vec<u8>)>> {
    let mut length = [0; 4];
    let mut filled = 0;
    while filled < length.len() {
        match input.read(&mut length[filled..]) {
            Ok(0) if filled == 0 => return Ok(None),
            Ok(0) => return Err(io::ErrorKind::UnexpectedEof.into()),
            Ok(read) => filled += read,
            Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
            Err(e) => return Err(e),
        }
    }
    let length = u32::from_le_bytes(length);
    if length == 0 || length > MAX_FRAME {
        return Err(invalid(&format!("a frame of {length} bytes")));
    }
    let mut tag = [0];
    input.read_exact(&mut tag)?;
    let mut body = vec![0; length as usize - 1];
    input.read_exact(&mut body)?;
    Ok(Some((tag[0], body)))
}

/// A frame's body, read from its start.
struct Body<'a>(&'a [u8]);

impl<'a> Body<'a> {
    fn take(&mut self, n: usize) -> io::Result<&'a [u8]> {
        let (head, rest) = self.0.split_at_checked(n).ok_or_else(short)?;
        self.0 = rest;
        Ok(head)
    }

    fn array<const N: usize>(&mut self) -> io::Result<[u8; N]> {
        let (head, rest) = self.0.split_first_chunk::<N>().ok_or_else(short)?;
        self.0 = rest;
        Ok(*head)
    }

    fn rest(&mut self) -> &'a [u8] {
        std::mem::take(&mut self.0)
    }

    fn text(&mut self) -> io::Result<String> {
        String::from_utf8(self.rest().to_vec()).map_err(|_| invalid("a sentence not in UTF-8"))
    }

    fn end(&self) -> io::Result<()> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(invalid("a frame longer than its tag's body"))
        }
    }
}

fn invalid(what: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, what)
}

fn short() -> io::Error {
    invalid("a frame shorter than its tag's body")
}

fn unknown(tag: u8) -> io::Error {
    invalid(&format!("a frame of unknown tag {tag:#04x}"))
}
