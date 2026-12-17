// SPDX-License-Identifier: Apache-2.0
//! Cells on a 2D mesh, XY routing and XY multicast.

/// A `w` x `h` mesh. Cell `c` sits at `(c % w, c / w)`; y grows southwards.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Mesh {
    pub w: u32,
    pub h: u32,
}

/// Output port of a router towards a neighbour.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dir {
    East,
    West,
    South,
    North,
}

/// All directions, in the order of their discriminants.
pub const DIRS: [Dir; 4] = [Dir::East, Dir::West, Dir::South, Dir::North];

impl Mesh {
    pub fn new(w: u32, h: u32) -> Self {
        assert!(w > 0 && h > 0, "empty mesh");
        Mesh { w, h }
    }

    pub fn square(p: u32) -> Self {
        Self::new(p, p)
    }

    pub fn cells(&self) -> usize {
        (self.w * self.h) as usize
    }

    pub fn cell(&self, x: u32, y: u32) -> u32 {
        debug_assert!(x < self.w && y < self.h);
        y * self.w + x
    }

    pub fn xy(&self, c: u32) -> (u32, u32) {
        (c % self.w, c / self.w)
    }

    pub fn distance(&self, a: u32, b: u32) -> u32 {
        let (ax, ay) = self.xy(a);
        let (bx, by) = self.xy(b);
        ax.abs_diff(bx) + ay.abs_diff(by)
    }

    /// Directed links between neighbouring cells.
    pub fn links(&self) -> u64 {
        let (w, h) = (self.w as u64, self.h as u64);
        2 * ((w - 1) * h + (h - 1) * w)
    }

    pub fn neighbour(&self, c: u32, d: Dir) -> u32 {
        let (x, y) = self.xy(c);
        match d {
            Dir::East => self.cell(x + 1, y),
            Dir::West => self.cell(x - 1, y),
            Dir::South => self.cell(x, y + 1),
            Dir::North => self.cell(x, y - 1),
        }
    }

    /// First hop from `at` towards `to` under XY routing (X first, then Y);
    /// `None` when `to` is `at`.
    pub fn first_hop(&self, at: u32, to: u32) -> Option<Dir> {
        let (ax, ay) = self.xy(at);
        let (tx, ty) = self.xy(to);
        if tx > ax {
            Some(Dir::East)
        } else if tx < ax {
            Some(Dir::West)
        } else if ty > ay {
            Some(Dir::South)
        } else if ty < ay {
            Some(Dir::North)
        } else {
            None
        }
    }

    /// Splits `dests` at router `at`: whether `at` itself is one of them, and
    /// the destinations to forward on each output port (indexed as `DIRS`).
    /// Applied at every router on the way, this builds the XY multicast tree:
    /// one copy per link, forking where the paths part.
    pub fn split(&self, at: u32, dests: &[u32]) -> (bool, [Vec<u32>; 4]) {
        let mut here = false;
        let mut out: [Vec<u32>; 4] = Default::default();
        for &d in dests {
            match self.first_hop(at, d) {
                None => here = true,
                Some(dir) => out[dir as usize].push(d),
            }
        }
        (here, out)
    }

    /// Links in the XY multicast tree from `src` to `dests`.
    pub fn tree_links(&self, src: u32, dests: &[u32]) -> u64 {
        let (_, out) = self.split(src, dests);
        let mut n = 0;
        for (i, group) in out.iter().enumerate() {
            if !group.is_empty() {
                n += 1 + self.tree_links(self.neighbour(src, DIRS[i]), group);
            }
        }
        n
    }
}
