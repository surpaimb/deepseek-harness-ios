import React from 'react';
import ReactDOM from 'react-dom';
import ReactDOMClient from 'react-dom/client';
import ReactJSX from 'react/jsx-runtime';
import Scheduler from 'scheduler';

export default Object.freeze({
  react: React,
  'react-dom': ReactDOM,
  'react-dom/client': ReactDOMClient,
  'react/jsx-runtime': ReactJSX,
  scheduler: Scheduler,
});
