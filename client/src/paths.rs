//! Paths of upload sources in the database. iOS may move the folder of an app with every
//! update, so everything inside the data directory is stored relative to it.

use std::{
    collections::HashSet,
    path::{Component, Path, PathBuf},
};

use rusqlite::{Connection, params};

use crate::{ClientError, Result, encoding::Id};

pub struct Base(PathBuf);

impl Base {
    pub const fn new(data: PathBuf) -> Self {
        Self(data)
    }

    /// The form for the database. The file has to exist.
    pub fn store(&self, path: &Path) -> Result<String> {
        // Resolves `..` and links, and /var against /private/var on iOS.
        let real = path.canonicalize()?;
        let stored = match real.strip_prefix(self.0.canonicalize()?) {
            Ok(inside) => inside.to_path_buf(),
            Err(_) => std::path::absolute(path)?,
        };
        text(&stored)
    }

    /// Relative paths never lead out of the data directory, not even through a link.
    pub fn resolve(&self, stored: &str) -> Result<PathBuf> {
        let stored = Path::new(stored);
        if stored.is_absolute() {
            return Ok(stored.to_path_buf());
        }
        if !is_plain(stored) {
            return Err(ClientError::input("path"));
        }
        let path = self.0.join(stored);
        match path.canonicalize() {
            Ok(real) if !real.starts_with(self.0.canonicalize()?) => {
                Err(ClientError::input("path"))
            }
            _ => Ok(path),
        }
    }

    /// Entries of earlier versions have absolute paths, possibly to where the data directory
    /// was before an update. The pictures in the staging folder tell where that was.
    pub fn migrate(&self, t: &Connection, account: Id) -> Result<()> {
        let rows: Vec<(Id, String, String)> = t
            .prepare("SELECT file_id, kind, path FROM upload_blobs WHERE substr(path, 1, 1) = '/'")?
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?, row.get(2)?)))?
            .collect::<rusqlite::Result<_>>()?;
        if rows.is_empty() {
            return Ok(());
        }
        let mut bases = HashSet::from([self.0.clone(), self.0.canonicalize()?]);
        for (id, kind, path) in &rows {
            let staged: PathBuf = [&account.to_string(), "staging", &id.to_string(), kind]
                .iter()
                .collect();
            let path = Path::new(path);
            if path.ends_with(&staged) {
                bases.extend(path.ancestors().nth(4).map(Path::to_path_buf));
            }
        }
        for (id, kind, path) in &rows {
            let inside = bases
                .iter()
                .filter_map(|base| Path::new(path).strip_prefix(base).ok())
                .find(|inside| is_plain(inside));
            if let Some(inside) = inside {
                t.execute(
                    "UPDATE upload_blobs SET path = ?3 WHERE file_id = ?1 AND kind = ?2",
                    params![id, kind, text(inside)?],
                )?;
            }
        }
        Ok(())
    }
}

fn is_plain(path: &Path) -> bool {
    path.components().next().is_some()
        && path
            .components()
            .all(|part| matches!(part, Component::Normal(_)))
}

fn text(path: &Path) -> Result<String> {
    path.to_str()
        .map(str::to_owned)
        .ok_or_else(|| ClientError::input("path"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn relative_paths_stay_inside() {
        let directory = tempfile::tempdir().unwrap();
        let data = directory.path().join("data");
        std::fs::create_dir_all(data.join("exports")).unwrap();
        let (inside, outside) = (data.join("exports/a"), directory.path().join("b"));
        std::fs::write(&inside, "a").unwrap();
        std::fs::write(&outside, "b").unwrap();
        std::os::unix::fs::symlink(&outside, data.join("link")).unwrap();
        let base = Base::new(data.clone());

        assert_eq!(base.store(&inside).unwrap(), "exports/a");
        assert_eq!(
            base.store(&data.join("exports/../exports/a")).unwrap(),
            "exports/a"
        );
        assert_eq!(base.resolve("exports/a").unwrap(), inside);
        for path in [&outside, &data.join("../b"), &data.join("link")] {
            assert!(base.store(path).unwrap().starts_with('/'));
        }
        assert_eq!(base.resolve(outside.to_str().unwrap()).unwrap(), outside);
        for path in ["../b", "exports/../../b", "", ".", "link"] {
            assert_eq!(
                base.resolve(path),
                Err(ClientError::input("path")),
                "{path}"
            );
        }
        assert!(base.store(&data.join("missing")).is_err());
    }

    #[test]
    fn earlier_entries_become_relative_even_after_a_move() {
        let directory = tempfile::tempdir().unwrap();
        let data = directory.path().join("data");
        std::fs::create_dir(&data).unwrap();
        let (account, id) = (Id::random().unwrap(), Id::random().unwrap());
        let db = crate::db::Database::open(&data.join("a.db"), &[1; 32]).unwrap();
        let old = "/var/old/data";
        let staged = format!("{account}/staging/{id}/thumbnail");
        let expected = [
            ("thumbnail", format!("{old}/{staged}"), staged.clone()),
            (
                "original",
                format!("{old}/exports/a.mov"),
                "exports/a.mov".to_owned(),
            ),
            ("preview", format!("{old}/../b"), format!("{old}/../b")),
            (
                "video_small",
                "/elsewhere/c".to_owned(),
                "/elsewhere/c".to_owned(),
            ),
        ];
        db.write(|t| {
            t.execute(
                "INSERT INTO uploads (file_id, created_at, mode, request) VALUES (?, 0, 'new', '')",
                [id],
            )?;
            for (kind, path, _) in &expected {
                t.execute(
                    "INSERT INTO upload_blobs (file_id, kind, path, delete_source, plain_size,
                         stored_size, header) VALUES (?, ?, ?, 0, 1, 1, x'')",
                    params![id, kind, path],
                )?;
            }
            let base = Base::new(data.clone());
            base.migrate(t, account)?;
            base.migrate(t, account)?;
            for (kind, _, path) in &expected {
                let stored: String = t.query_row(
                    "SELECT path FROM upload_blobs WHERE kind = ?",
                    [kind],
                    |row| row.get(0),
                )?;
                assert_eq!(&stored, path);
            }
            Ok(())
        })
        .unwrap();
    }
}
