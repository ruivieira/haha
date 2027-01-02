(def description
  (string "Write the complete Markdown plan to the active plan file in plan mode.\n"
          "\n"
          "Use ONLY when plan mode is active. Replaces the entire plan file content.\n"
          "The host rejects writes to any other file in plan mode."))

(def schema
  {:type "object"
   :properties {:content {:type "string"
                          :description "The complete plan as Markdown"}}
   :required ["content"]})

(defn header [input]
  (def content (when (or (table? input) (struct? input))
                 (get input :content)))
  (when (string? content)
    (string "plan (" (length content) " chars)")))

(defn error-result [text]
  {:text text :output text :annotation "" :is-error true})

(defn handler [input]
  (def content (when (or (table? input) (struct? input))
                 (get input :content)))
  (if (not (string? content))
    (error-result "invalid arguments for plan_write: expected a JSON object with a string field 'content'")
    (let [res (try (haha/plan/write content) ([err] {:error (string err)}))]
      (if (and (or (table? res) (struct? res)) (get res :error))
        (error-result (string "plan_write: " (get res :error)))
        (if (string? res)
          {:text res :output res :annotation "" :is-error false}
          (error-result "plan_write: invalid response from host"))))))

(haha/register-tool
  {:name "plan_write"
   :description description
   :schema schema
   :audiences "main"
   :handler handler
   :header header})
