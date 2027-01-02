(def description
  (string "Queue a steering message for a running or queued sub-agent task.\n"
          "\n"
          "Set `interrupt` to true to stop the current model stream or tool call and continue with the message immediately."))

(def schema
  {:type "object"
   :properties {:id {:type "string" :description "Task id returned by task"}
                :message {:type "string" :description "Message to queue for the task"}
                :interrupt {:type "boolean" :description "Interrupt the current step and deliver the message now"}}
   :required ["id" "message"]})

(defn header [input]
  (when (or (table? input) (struct? input))
    (def id (get input :id))
    (when (string? id) id)))

(defn error-result [text]
  {:text text :output text :annotation "" :is-error true})

(defn handler [input]
  (if (not (or (table? input) (struct? input)))
    (error-result "invalid arguments for task_message: expected a JSON object")
    (let [id (get input :id)
          message (get input :message)
          interrupt (get input :interrupt)]
      (cond
        (not (and (string? id) (> (length (string/trim id)) 0)))
        (error-result "invalid arguments for task_message: 'id' must be a non-empty task id")

        (not (and (string? message) (> (length (string/trim message)) 0)))
        (error-result "invalid arguments for task_message: 'message' must be a non-empty string")

        (not (or (nil? interrupt) (boolean? interrupt)))
        (error-result "invalid arguments for task_message: 'interrupt' must be a boolean")

        (let [req @{:id (string/trim id)
                    :message message
                    :interrupt (= interrupt true)}
              res (try (haha/subagent/message req) ([err] {:error (string err)}))]
          (if (and (or (table? res) (struct? res)) (get res :error))
            (error-result (string "task_message: " (get res :error)))
            (let [text (if (= (get res :interrupted) true)
                         (string "Interrupted " (string/trim id) " with the message.")
                         (string "Message queued for " (string/trim id) "."))]
              {:text text :output text :annotation "" :is-error false})))))))

(haha/register-tool
  {:name "task_message"
   :description description
   :schema schema
   :audiences "main"
   :handler handler
   :header header})
