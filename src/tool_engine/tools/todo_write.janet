(def description
  (string "Create or update a structured todo list to track tasks.\n"
          "\n"
          "**Use after EACH completed step!**\n"
          "\n"
          "- Send the complete list each time (replace-all semantics).\n"
          "- Use ONLY for multi-step work (3+ steps).\n"
          "- Skip for trivial tasks."))

(def schema
  {:type "object"
   :properties {:todos {:type "array"
                        :description "The updated todo list"
                        :items {:type "object"
                                :required ["content" "status"]
                                :properties {:content {:type "string"
                                                       :description "Task description"}
                                             :status {:type "string"
                                                      :enum ["pending" "in_progress" "completed" "cancelled"]
                                                      :description "Task status ('done' is accepted as an alias for 'completed')"}
                                             :priority {:type "string"
                                                        :enum ["high" "medium" "low"]
                                                        :description "Task priority"}}}}}
   :required ["todos"]})

(defn header [input]
  (def todos (get input :todos))
  (when (or (array? todos) (tuple? todos))
    (string (length todos) " todos")))

(defn error-result [text]
  {:text text :output text :annotation "" :is-error true})

(defn handler [input]
  (def res (try (haha/todo/update input) ([err] {:error (string err)})))
  (if (and (or (table? res) (struct? res)) (get res :error))
    (error-result (string "invalid arguments for todo_write: " (get res :error)))
    {:text (get res :text)
     :output (get res :output)
     :annotation ""
     :is-error false}))

(haha/register-prompt-hint
  "- Use todo_write for multi-step tasks (3+ steps); update **after EACH step** (done + next in_progress), never batched at the end.")

(haha/register-tool
  {:name "todo_write"
   :description description
   :schema schema
   :handler handler
   :header header})
