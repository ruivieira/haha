(def edit-description
  (string "Replace an exact string match in a file.\n"
          "\n"
          "- The old_string must appear exactly once unless replace_all is true.\n"
          "- Read the file first to get exact content.\n"
          "- When copying text from read output, do NOT include the line number prefix (e.g. `42: `) - only the content after it.\n"
          "- Prefer this over write for targeted changes - it uses far fewer tokens.\n"
          "- Use replace_all for renaming across a file.\n"))

(def edit-schema
  {:type "object"
   :properties {:path {:type "string"
                       :description "Absolute path to the file"}
                :old_string {:type "string"
                             :description "Exact string to find (must match uniquely unless replace_all is true)"}
                :new_string {:type "string"
                             :description "Replacement string"}
                :replace_all {:type "boolean"
                              :description "Replace all occurrences (default false)"}}
   :required ["path" "old_string" "new_string"]})

(defn edit-nullish? [v]
  (or (nil? v) (= v :null)))

(defn edit-field [input k]
  (when (or (table? input) (struct? input))
    (def v (get input k))
    (when (not (edit-nullish? v))
      v)))

(defn edit-path-field [input]
  (def raw (or (edit-field input :path) (edit-field input :file_path)))
  (when (string? raw) raw))

(defn edit-header [input]
  (or (edit-path-field input) ""))

(defn edit-scope [input]
  (edit-path-field input))

(defn edit-handler [input]
  (haha/file/edit input))

(haha/register-tool
  {:name "edit"
   :description edit-description
   :schema edit-schema
   :audiences ["main" "general_sub"]
   :handler edit-handler
   :header edit-header
   :scope edit-scope})
