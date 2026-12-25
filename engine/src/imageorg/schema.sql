-- Shared by the Python engine (creates and migrates) and the Swift app (reads; writes only `reviews`).
-- All timestamps are Unix epoch seconds (REAL). All paths are absolute. Bounding boxes are 0..1, origin TOP-LEFT.
CREATE TABLE IF NOT EXISTS roots (
  id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE, added_at REAL NOT NULL, last_indexed_at REAL
);
CREATE TABLE IF NOT EXISTS source_dirs (id INTEGER PRIMARY KEY, path TEXT NOT NULL UNIQUE);
CREATE TABLE IF NOT EXISTS source_files (  -- source photos already fingerprinted; finds the original of a saved copy
  path TEXT PRIMARY KEY, size_bytes INTEGER NOT NULL, mtime REAL NOT NULL, sha256 TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_source_files_sha ON source_files(sha256);
CREATE TABLE IF NOT EXISTS images (
  id INTEGER PRIMARY KEY,
  root_id INTEGER NOT NULL REFERENCES roots(id) ON DELETE CASCADE,
  path TEXT NOT NULL UNIQUE,
  filename TEXT NOT NULL,
  folder TEXT NOT NULL,                 -- absolute parent directory
  ext TEXT NOT NULL,                    -- lowercase, no dot
  size_bytes INTEGER, width INTEGER, height INTEGER,
  mtime REAL NOT NULL,
  created_at REAL NOT NULL,             -- earlier of birthtime and mtime; used for date grouping
  sha256 TEXT,                          -- NULL while cloud_only
  status TEXT NOT NULL DEFAULT 'present' CHECK (status IN ('present','cloud_only','missing','trashed')),
  has_workflow INTEGER NOT NULL DEFAULT 0,
  is_composite INTEGER,                 -- 1 = comparison sheet / stitched output, 0 = no, NULL = could not tell
  positive_prompt TEXT, negative_prompt TEXT,
  model_name TEXT,                      -- primary diffusion model, cleaned for display
  model_family TEXT,                    -- e.g. 'Qwen Image Edit', 'Flux 2', 'SDXL'
  seed INTEGER, steps INTEGER, cfg REAL, sampler TEXT, scheduler TEXT,
  has_likeness_transfer INTEGER NOT NULL DEFAULT 0,
  likeness_method TEXT,                 -- e.g. 'bfs_head_v5', 'ReActor'
  workflow_sig TEXT,                    -- hash of graph structure
  prompt_group INTEGER, prompt_label TEXT,  -- similar prompts share a group id; label is short text
  source_key TEXT, source_label TEXT,   -- same set of source images => same key
  subject TEXT,                         -- automatic subject; reviews.subject_override wins when set
  indexed_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_images_root ON images(root_id);
CREATE INDEX IF NOT EXISTS idx_images_sha ON images(sha256);
CREATE INDEX IF NOT EXISTS idx_images_status ON images(status);
CREATE TABLE IF NOT EXISTS image_models (
  image_id INTEGER NOT NULL REFERENCES images(id) ON DELETE CASCADE,
  kind TEXT NOT NULL,                   -- 'diffusion','lora','vae','text_encoder','upscaler','controlnet','other'
  name TEXT NOT NULL, strength REAL
);
CREATE INDEX IF NOT EXISTS idx_image_models ON image_models(image_id);
CREATE TABLE IF NOT EXISTS image_sources (
  id INTEGER PRIMARY KEY,
  image_id INTEGER NOT NULL REFERENCES images(id) ON DELETE CASCADE,
  node_id TEXT, node_title TEXT,
  role TEXT NOT NULL CHECK (role IN ('face','body','reference','unknown')),
  filename TEXT NOT NULL,               -- exactly as stored in the workflow
  resolved_path TEXT,                   -- vault copy when available, else original
  sha256 TEXT,
  match_status TEXT NOT NULL CHECK (match_status IN ('found','ambiguous','cloud_only','missing'))
);
CREATE INDEX IF NOT EXISTS idx_image_sources ON image_sources(image_id);
CREATE TABLE IF NOT EXISTS image_looks (  -- what versions.py compares; can be made again from the images
  image_id INTEGER PRIMARY KEY REFERENCES images(id) ON DELETE CASCADE,
  method INTEGER NOT NULL, mtime REAL NOT NULL,  -- of the image when it was looked at
  origin TEXT NOT NULL CHECK (origin IN ('file','preview')),
  run TEXT,                             -- the same for all images from one run of a workflow, on any computer
  aspect REAL, look BLOB NOT NULL       -- empty when there is nothing to compare
);
CREATE TABLE IF NOT EXISTS image_versions (  -- only images that have other versions
  image_id INTEGER PRIMARY KEY REFERENCES images(id) ON DELETE CASCADE,
  set_id INTEGER NOT NULL               -- lowest image id in the set
);
CREATE TABLE IF NOT EXISTS image_sheets (  -- comparison sheets whose finished picture was saved as well, see sheets.py
  image_id INTEGER PRIMARY KEY REFERENCES images(id) ON DELETE CASCADE,
  shows INTEGER NOT NULL REFERENCES images(id) ON DELETE CASCADE,
  x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL  -- where in the sheet
);
CREATE TABLE IF NOT EXISTS analyses (
  image_id INTEGER PRIMARY KEY REFERENCES images(id) ON DELETE CASCADE,  -- latest run only
  engine_version TEXT NOT NULL, model TEXT,
  grade REAL,                           -- 0..100, NULL when error
  letter TEXT,                          -- A,B,C,D,F
  verdict TEXT CHECK (verdict IN ('pass','review','fail')),
  summary TEXT,
  likeness_score REAL,                  -- 0..100, NULL when not graded
  likeness_cosine REAL,
  likeness_verdict TEXT NOT NULL DEFAULT 'not_graded' CHECK (likeness_verdict IN ('pass','review','fail','not_graded')),
  likeness_reason TEXT,                 -- plain-language reason, always set when not_graded
  likeness_source_id INTEGER,           -- image_sources.id compared against
  sharpness REAL, aesthetic REAL,
  duration_s REAL, analyzed_at REAL NOT NULL, error TEXT, raw_json TEXT
);
-- Grades that still miss a check only this Mac can do, because it was to be kept free (setting `remote_only`).
CREATE TABLE IF NOT EXISTS postponed (
  image_id INTEGER PRIMARY KEY REFERENCES images(id) ON DELETE CASCADE,
  what TEXT NOT NULL                    -- 'hand', 'prompt' or both with a space; raw_json says which close-ups
);
CREATE TABLE IF NOT EXISTS issues (
  id INTEGER PRIMARY KEY,
  image_id INTEGER NOT NULL REFERENCES images(id) ON DELETE CASCADE,
  category TEXT NOT NULL CHECK (category IN ('face','eyes','teeth','hands','limbs','anatomy','skin','text','background','seam','blur','lighting','likeness','other')),
  severity INTEGER NOT NULL CHECK (severity BETWEEN 1 AND 5),
  confidence REAL NOT NULL DEFAULT 0.5,
  description TEXT NOT NULL,
  detector TEXT NOT NULL,               -- 'vlm:full','vlm:scene','vlm:fit','vlm:face','vlm:hand','vlm:mouth','vision','likeness'
  x REAL, y REAL, w REAL, h REAL
);
CREATE INDEX IF NOT EXISTS idx_issues_image ON issues(image_id);
CREATE TABLE IF NOT EXISTS reviews (    -- written by the Swift app
  image_id INTEGER PRIMARY KEY REFERENCES images(id) ON DELETE CASCADE,
  decision TEXT NOT NULL DEFAULT 'none' CHECK (decision IN ('none','keep','reject')),
  rating INTEGER NOT NULL DEFAULT 0 CHECK (rating BETWEEN 0 AND 5),
  subject_override TEXT, notes TEXT, reviewed_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS file_batches (
  id INTEGER PRIMARY KEY, kind TEXT NOT NULL CHECK (kind IN ('organize','trash')),
  template TEXT, dest TEXT, created_at REAL NOT NULL, undone_at REAL
);
CREATE TABLE IF NOT EXISTS file_ops (
  id INTEGER PRIMARY KEY, batch_id INTEGER NOT NULL REFERENCES file_batches(id) ON DELETE CASCADE,
  image_id INTEGER REFERENCES images(id) ON DELETE SET NULL,
  src TEXT NOT NULL, dst TEXT,          -- for trash, dst is the path inside the Trash
  state TEXT NOT NULL CHECK (state IN ('pending','done','failed','undone')), error TEXT
);
CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);
-- What it takes to try an image again. Kept here on its own, so it outlives the file, the image's row and its folder.
CREATE TABLE IF NOT EXISTS recipes (
  id INTEGER PRIMARY KEY,
  fingerprint TEXT NOT NULL UNIQUE,     -- of the workflow without its seeds, so another seed joins the same recipe
  created_at REAL NOT NULL, updated_at REAL NOT NULL,
  state TEXT NOT NULL DEFAULT 'try' CHECK (state IN ('try','done')),   -- written by the app, like `note`
  note TEXT,                            -- what to try next
  -- Everything below is about one image, the one the recipe shows.
  filename TEXT NOT NULL, made_at REAL, subject TEXT, width INTEGER, height INTEGER,
  positive_prompt TEXT, negative_prompt TEXT, model_name TEXT, model_family TEXT,
  seed INTEGER, steps INTEGER, cfg REAL, sampler TEXT, scheduler TEXT,
  grade REAL, letter TEXT, summary TEXT,
  details TEXT NOT NULL,                -- JSON: {"models":[{kind,name,strength}],"sources":[{role,filename}],"issues":[{category,severity,description}]}
  prompt_data BLOB, workflow_data BLOB, -- the texts ComfyUI put into the file, unchanged, as UTF-8 in raw DEFLATE
  preview BLOB                          -- JPEG from the engine or HEIC from the app, at most 640 or 1024 pixels
);
CREATE TABLE IF NOT EXISTS recipe_images (  -- every image a recipe was saved from
  id INTEGER PRIMARY KEY,
  recipe_id INTEGER NOT NULL REFERENCES recipes(id) ON DELETE CASCADE,
  image_id INTEGER REFERENCES images(id) ON DELETE SET NULL,
  is_shown INTEGER NOT NULL DEFAULT 0,  -- the one the recipe shows
  sha256 TEXT, filename TEXT NOT NULL, seed INTEGER, width INTEGER, height INTEGER, grade REAL, letter TEXT, added_at REAL NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_recipe_images_recipe ON recipe_images(recipe_id);
CREATE INDEX IF NOT EXISTS idx_recipe_images_image ON recipe_images(image_id);
CREATE INDEX IF NOT EXISTS idx_recipe_images_sha ON recipe_images(sha256);
