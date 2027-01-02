(def write-description
  (string "Write content to a file, replacing existing content.\n"
          "\n"
          "- Creates parent directories if needed.\n"
          "- Overwriting a file that ends with a newline keeps one when `content` omits it.\n"
          "- Always read the file first before writing.\n"
          "- NEVER create files unless absolutely necessary - prefer editing existing files.\n"
          "- NEVER proactively create documentation files (*.md) or README files. Only create documentation files if explicitly requested by the User."))

(def write-schema
  {:type "object"
   :properties {:path {:type "string"
                       :description "Absolute path to the file"}
                :content {:type "string"
                          :description "The complete file content to write"}
                :append {:type "boolean"
                         :description "Add content to the end of the file instead of replacing it"}}
   :required ["path" "content"]})

(defn write-nullish? [v]
  (or (nil? v) (= v :null)))

(defn write-field [input k]
  (when (or (table? input) (struct? input))
    (def v (get input k))
    (when (not (write-nullish? v))
      v)))

(defn write-path-field [input]
  (def raw (or (write-field input :path) (write-field input :file_path)))
  (when (string? raw) raw))

(defn write-header [input]
  (or (write-path-field input) ""))

(defn write-scope [input]
  (write-path-field input))

(defn write-handler [input]
  (haha/file/write input))

(haha/register-tool
  {:name "write"
   :description write-description
   :schema write-schema
   :audiences ["main" "general_sub"]
   :handler write-handler
   :header write-header
   :scope write-scope})
