(def description
  "Request cancellation of a running or queued sub-agent task by id.")

(def schema
  {:type "object"
   :properties {:id {:type "string" :description "Task id returned by task"}}
   :required ["id"]})

(defn header [input]
  (when (or (table? input) (struct? input))
    (def id (get input :id))
    (when (string? id) id)))

(defn error-result [text]
  {:text text :output text :annotation "" :is-error true})

(defn handler [input]
  (if (not (or (table? input) (struct? input)))
    (error-result "invalid arguments for task_stop: expected a JSON object")
    (let [id (get input :id)]
      (if (not (and (string? id) (> (length (string/trim id)) 0)))
        (error-result "invalid arguments for task_stop: 'id' must be a non-empty task id")
        (let [trimmed (string/trim id)
              res (try (haha/subagent/stop trimmed) ([err] {:error (string err)}))]
          (if (and (or (table? res) (struct? res)) (get res :error))
            (error-result (string "task_stop: " (get res :error)))
            (let [text (or (get res :text) (string "Stop requested for " trimmed "."))]
              {:text text :output (or (get res :output) text) :annotation (or (get res :annotation) "") :is-error false})))))))

(haha/register-tool
  {:name "task_stop"
   :description description
   :schema schema
   :audiences "main"
   :handler handler
   :header header})
