// SPDX-License-Identifier: AGPL-3.0-or-later
import { mount } from 'svelte';
import './app.css';
import App from './App.svelte';
import { loadConfig } from './config.js';

// どこの API かを /config.json から読んでから、頁を出す。
loadConfig().then(() => mount(App, { target: document.getElementById('app') }));
