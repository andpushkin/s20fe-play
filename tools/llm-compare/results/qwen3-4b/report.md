## Qwen3-4B: DSP vs GPU vs CPU

| Qwen3-4B                                | DSP (cdsp-qwen) |
|-----------------------------------------|-----------------|
| load time, s                            | 4.4             |
| quiz: right answers                     | 29 / 32         |
| long text (573 tokens): answer right    | yes             |
| long text (1638 tokens): answer right   | yes             |
| prompt speed, short prompts (tok/s)     | 14.7            |
| prompt speed, 573 tokens (tok/s)        | 12.4            |
| prompt speed, 1638 tokens (tok/s)       | 10.0            |
| generation speed, long answers (tok/s)  | 8.1             |
| generation speed, short answers (tok/s) | 8.5             |
| CPU: busy cores, average (of 8)         | 1.03            |
| GPU: share of time above idle clock     | 0 %             |
| hottest CPU / GPU / DSP sensor, °C      | 86 / 66 / 72    |
| lowest available memory, MB             | 2141            |
| battery power, W                        | on charger      |
| quiz answers identical to the DSP's     | —               |
