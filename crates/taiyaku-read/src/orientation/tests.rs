use std::cell::Cell;
use std::io;

use super::*;
use crate::test_support::{jpeg_page, with_exif_orientation};

/// A reader of `bytes` counting what it hands out in `pulled`.
struct Counted<'a> {
    bytes: &'a [u8],
    pulled: &'a Cell<usize>,
}

impl Read for Counted<'_> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.bytes.read(buf)?;
        self.pulled.set(self.pulled.get() + n);
        Ok(n)
    }
}

/// A turned JPEG followed by 64 KiB, a scan's worth, is read for its
/// orientation past its headers' end and to under twice it; a page that is no
/// JPEG, to its first three bytes. Each answers what its whole bytes answer.
#[test]
fn a_page_is_read_for_its_orientation_no_further_than_twice_its_headers() {
    let mut turned = with_exif_orientation(&jpeg_page(16, 24), 6);
    let Walk::Ended { end, .. } = walk(&turned) else {
        panic!("premise: the headers end");
    };
    turned.extend_from_slice(&[0; 64 * 1024]);
    let not_a_jpeg = vec![0x89; 64 * 1024];
    let read = |page: &[u8]| {
        let pulled = Cell::new(0);
        let orientation = read_orientation(Counted {
            bytes: page,
            pulled: &pulled,
        })
        .expect("reads");
        (orientation, pulled.get())
    };

    let (orientation, pulled) = read(&turned);
    assert_eq!(
        (orientation, (end..2 * end).contains(&pulled)),
        (Some(Orientation::Rotate90), true),
        "(the orientation, read past {end} and under twice it: {pulled})"
    );
    assert_eq!(exif_orientation(&turned), orientation, "the whole page's");
    assert_eq!(read(&not_a_jpeg), (None, 3), "no JPEG");
    assert_eq!(exif_orientation(&not_a_jpeg), None, "the whole page's");
}

/// A read the system fails is an error, not an orientation of none: the
/// page's height is then left unmeasured rather than measured unturned.
#[test]
fn a_read_that_fails_is_an_error() {
    struct Failing;
    impl Read for Failing {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            Err(io::Error::from_raw_os_error(5))
        }
    }
    assert_eq!(
        read_orientation(Failing).map_err(|e| e.raw_os_error()),
        Err(Some(5))
    );
}
