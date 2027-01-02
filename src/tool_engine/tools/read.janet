(def read-description
  (string "Read a file. Returns contents with line numbers (1-indexed).\n"
          "\n"
          "- Supports absolute, relative, and ~/ paths.\n"
          "- **offset** and **limit** are required. Use offset=1 to start at the top of the file.\n"
          "- Use limit=0 to read until the end of file (capped at 2000 lines).\n"
          "- A negative offset counts from the end: offset=-20 with limit=0 reads the last 20 lines.\n"
          "- Use **bash** (for example `grep -n` or `rg -n`) first to find the offset and limit.\n"
          "- Only read the sections you actually need.\n"
          "- Use truncation hints (e.g. \"truncated lines X-Y\") to continue with the correct offset.\n"
          "- Do not reread the same range (same file and same offset).\n"
          "- Prefer bash (`grep -n` or `rg -n`) to locate content instead of scanning full files.\n"
          "- Call in parallel when reading multiple files.\n"
          "- Avoid tiny repeated slices - read a larger window if you need more context."))

(def read-schema
  {:type "object"
   :properties {:path {:type "string"
                       :description "Absolute path to the file"}
                :offset {:type "integer"
                         :description "Line number to start from (1-indexed). Use 1 for the top of the file, or the line number that `grep -n` or `rg -n` in bash gave. Negative counts from the end: -20 starts at the 20th line from the end."}
                :limit {:type "integer"
                        :description "Max number of lines to read. Use 0 to read until end of file (capped at 2000 lines)."}}
   :required ["path" "offset" "limit"]})

(defn read-nullish? [v]
  (or (nil? v) (= v :null)))

(defn read-field [input k]
  (when (or (table? input) (struct? input))
    (def v (get input k))
    (when (not (read-nullish? v))
      v)))

(defn read-path-field [input]
  (def raw (or (read-field input :path) (read-field input :file_path)))
  (when (string? raw) raw))

(defn read-header [input]
  (def path (or (read-path-field input) ""))
  (def raw-offset (read-field input :offset))
  (def raw-limit (read-field input :limit))
  (def start (if (number? raw-offset) raw-offset 1))
  (if (and (> start 0) (number? raw-limit) (> raw-limit 0))
    (string path ":" start "-" (+ start raw-limit -1))
    (string path ":" start)))

(defn read-scope [input]
  (read-path-field input))

(defn read-handler [input]
  (haha/file/read input))

(haha/register-prompt-hint
  "- When using the **read** tool, only read the sections you actually need.")

(haha/register-tool
  {:name "read"
   :description read-description
   :schema read-schema
   :audiences "model"
   :handler read-handler
   :header read-header
   :scope read-scope})
