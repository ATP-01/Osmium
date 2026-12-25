// SPDX-License-Identifier: GPL-3.0-only
//! Frame syslog records without passing the tail of an oversized record to a caller.

const MAX_LINE_BYTES: usize = 65536;

#[derive(Default)]
pub(crate) struct SyslogLines {
    pending: Vec<u8>,
    discarding: bool,
}

impl SyslogLines {
    pub(crate) fn push(&mut self, bytes: &[u8], mut on_line: impl FnMut(&[u8])) {
        for &byte in bytes {
            if byte == b'\n' || byte == 0 {
                if !self.discarding && !self.pending.is_empty() {
                    on_line(&self.pending);
                }
                self.pending.clear();
                self.discarding = false;
            } else if byte != b'\r' && !self.discarding {
                if self.pending.len() == MAX_LINE_BYTES {
                    // Stay in discard mode until the record's delimiter, even
                    // when it arrives in a later socket read.
                    self.pending.clear();
                    self.discarding = true;
                } else {
                    self.pending.push(byte);
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn collect(input: &[u8], chunk_size: usize) -> Vec<Vec<u8>> {
        let mut lines = SyslogLines::default();
        let mut received = Vec::new();
        for chunk in input.chunks(chunk_size) {
            lines.push(chunk, |line| received.push(line.to_vec()));
        }
        received
    }

    #[test]
    fn accepts_the_exact_limit_and_the_next_record() {
        let mut input = vec![b'a'; MAX_LINE_BYTES];
        input.extend_from_slice(b"\nnext\0");
        assert_eq!(
            collect(&input, 4096),
            vec![vec![b'a'; MAX_LINE_BYTES], b"next".to_vec()]
        );
    }

    #[test]
    fn discards_the_entire_oversized_record() {
        for delimiter in [b'\n', 0] {
            let mut input = vec![b'a'; MAX_LINE_BYTES + 1];
            input.extend_from_slice(b"sound: should not reach the parser");
            input.push(delimiter);
            input.extend_from_slice(b"next complete record\n");
            assert_eq!(
                collect(&input, input.len()),
                vec![b"next complete record".to_vec()]
            );
        }
    }

    #[test]
    fn keeps_discarding_across_socket_reads() {
        let mut input = vec![b'a'; MAX_LINE_BYTES + 1];
        input.extend_from_slice(b"tail\r\r\rstill tail\0next\n");
        for chunk_size in [1, 4096, MAX_LINE_BYTES, MAX_LINE_BYTES + 1] {
            assert_eq!(collect(&input, chunk_size), vec![b"next".to_vec()]);
        }
    }

    #[test]
    fn drops_consecutive_overlong_records_and_recovers() {
        let mut input = vec![b'a'; MAX_LINE_BYTES * 3 + 19];
        input.push(b'\n');
        input.extend(vec![b'b'; MAX_LINE_BYTES + 9]);
        input.extend_from_slice(b"\0good\r\n");
        assert_eq!(collect(&input, 4096), vec![b"good".to_vec()]);
    }

    #[test]
    fn preserves_delimiters_carriage_returns_and_split_utf8() {
        let input = "\n\0first\r\n通知.wav\0last\nunterminated".as_bytes();
        assert_eq!(
            collect(input, 1),
            vec![
                b"first".to_vec(),
                "通知.wav".as_bytes().to_vec(),
                b"last".to_vec()
            ]
        );
    }

    #[test]
    fn carriage_returns_do_not_consume_the_existing_record_budget() {
        let mut input = vec![b'a'; MAX_LINE_BYTES];
        input.extend_from_slice(b"\r\r\n");
        assert_eq!(collect(&input, 4096), vec![vec![b'a'; MAX_LINE_BYTES]]);
    }
}
