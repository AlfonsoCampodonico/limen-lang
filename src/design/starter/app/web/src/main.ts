import { client, type Todo } from "./api";

// Its methods and types are the routes in ../todos.lmn.
const api = client();

const form = document.querySelector<HTMLFormElement>("#new")!;
const problem = document.querySelector("#problem")!;
const list = document.querySelector("#todos")!;

// Do what a click asks for, show the todos again, and say what went wrong.
async function act(work?: () => Promise<unknown>) {
  problem.textContent = "";
  try {
    await work?.();
    list.replaceChildren(...(await api.list()).map(row));
  } catch (e) {
    problem.textContent = e instanceof Error ? e.message : String(e);
  }
}

function row(todo: Todo) {
  const li = document.createElement("li");
  li.classList.toggle("done", todo.done);
  const label = document.createElement("label");
  const box = document.createElement("input");
  box.type = "checkbox";
  box.checked = todo.done;
  box.onchange = () => act(() => api.change(todo.id, { done: box.checked }));
  label.append(box, " ", todo.title);
  const gone = document.createElement("button");
  gone.textContent = "Remove";
  gone.onclick = () => act(() => api.remove(todo.id));
  li.append(label, gone);
  return li;
}

form.onsubmit = (e) => {
  e.preventDefault();
  const title = String(new FormData(form).get("title"));
  act(async () => {
    await api.add({ title });
    form.reset();
  });
};

act();
