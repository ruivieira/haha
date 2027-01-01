(def info (haha/skills/info))
(def preset (get info :preset))
(def supports-query (get info :supports-query))
(def catalog (get info :catalog))

(def description
  (string "Load a skill that provides instructions and workflows for specific tasks." catalog))

(def schema
  (if supports-query
    {:type "object"
     :properties {:name {:type "string" :description "Name of the skill to load"}
                  :query {:type "string" :description "Search query for matching skills"}}}
    {:type "object"
     :properties {:name {:type "string" :description "Name of the skill to load"}}
     :required ["name"]}))

(defn result [text is-error]
  {:text text :output text :annotation "" :is-error is-error})

(defn error-result [text]
  (result text true))

(defn search-lines [hits]
  (def buf @"")
  (var i 0)
  (while (< i (length hits))
    (def hit (get hits i))
    (buffer/push-string buf "- ")
    (buffer/push-string buf (get hit :name))
    (buffer/push-string buf ": ")
    (buffer/push-string buf (or (get hit :description) ""))
    (buffer/push-string buf "\n")
    (set i (+ i 1)))
  buf)

(defn handler [input]
  (def name (get input :name))
  (if (nil? name)
    (if (not supports-query)
      (error-result "error: name is required")
      (let [query (get input :query)]
        (if (nil? query)
          (error-result "error: name or query is required")
          (if (or (not (string? query)) (= 0 (length (string/trim query))))
            (error-result "error: query is required")
            (let [hits (haha/skills/search query)]
              (if (= 0 (length hits))
                (result (string "no skills matched: " query (haha/skills/catalog)) false)
                (let [buf (search-lines hits)]
                  (buffer/push-string buf "Loading by name uses the current catalog. Search again if skill files changed.")
                  (result (string buf) false))))))))
    (let [res (try (haha/skills/load name) ([err] {:load-error (string err)}))]
      (if (and (or (table? res) (struct? res)) (get res :load-error))
        (error-result (string "error: " (get res :load-error)))
        (if (nil? res)
          (error-result (string "skill not found: " name (haha/skills/catalog)))
          (result (string (get res :location) "\n" (get res :body)) false))))))

(defn header [input]
  (or (get input :name) (get input :query)))

(haha/register-tool
  {:name "skill"
   :description description
   :schema schema
   :handler handler
   :header header})
