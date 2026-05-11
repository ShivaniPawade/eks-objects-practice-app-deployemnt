import { useState, useEffect } from "react";

const API = process.env.REACT_APP_API_URL || "";

export default function App() {
  const [todos, setTodos] = useState([]);
  const [text, setText] = useState("");

  const fetchTodos = () =>
    fetch(`${API}/todos`).then((r) => r.json()).then(setTodos).catch(console.error);

  useEffect(() => { fetchTodos(); }, []);

  const addTodo = () => {
    if (!text.trim()) return;
    fetch(`${API}/todos`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ text }),
    }).then(fetchTodos);
    setText("");
  };

  const deleteTodo = (id) =>
    fetch(`${API}/todos/${id}`, { method: "DELETE" }).then(fetchTodos);

  return (
    <div style={{ maxWidth: 500, margin: "60px auto", fontFamily: "sans-serif" }}>
      <h1>EKS Todo App</h1>
      <div style={{ display: "flex", gap: 8 }}>
        <input
          value={text}
          onChange={(e) => setText(e.target.value)}
          onKeyDown={(e) => e.key === "Enter" && addTodo()}
          placeholder="Add a todo..."
          style={{ flex: 1, padding: 8, fontSize: 16 }}
        />
        <button onClick={addTodo} style={{ padding: "8px 16px" }}>Add</button>
      </div>
      <ul style={{ marginTop: 20, padding: 0, listStyle: "none" }}>
        {todos.map((t) => (
          <li key={t.id} style={{ display: "flex", justifyContent: "space-between", padding: "10px 0", borderBottom: "1px solid #eee" }}>
            <span>{t.text}</span>
            <button onClick={() => deleteTodo(t.id)} style={{ background: "none", border: "none", cursor: "pointer", color: "red" }}>✕</button>
          </li>
        ))}
      </ul>
    </div>
  );
}
