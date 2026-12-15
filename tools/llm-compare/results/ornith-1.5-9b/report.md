## Ornith-1.5-9B: DSP vs GPU vs CPU

| Ornith-1.5-9B                           | DSP (cdsp-qwen) | GPU (MNN OpenCL) | CPU (MNN, 4 big cores) |
|-----------------------------------------|-----------------|------------------|------------------------|
| load time, s                            | 7.5             | 45.0             | 34.1                   |
| quiz: right answers                     | 29 / 32         | 29 / 32          | 30 / 32                |
| long text (584 tokens): answer right    | yes             | yes              | yes                    |
| long text (1670 tokens): answer right   | yes             | no               | yes                    |
| prompt speed, short prompts (tok/s)     | 10.8            | 7.6              | 13.8                   |
| prompt speed, 584 tokens (tok/s)        | 10.7            | 17.4             | 14.0                   |
| prompt speed, 1670 tokens (tok/s)       | 10.5            | 20.7             | 14.4                   |
| generation speed, long answers (tok/s)  | 3.8             | 3.7              | 4.7                    |
| generation speed, short answers (tok/s) | 3.9             | 3.6              | 4.8                    |
| CPU: busy cores, average (of 8)         | 0.97            | 0.65             | 3.69                   |
| GPU: share of time above idle clock     | 0 %             | 95 %             | 0 %                    |
| hottest CPU / GPU / DSP sensor, °C      | 86 / 64 / 73    | 85 / 83 / 70     | 86 / 72 / 72           |
| lowest available memory, MB             | 627             | 0                | 0                      |
| battery power, W                        | on charger      | on charger       | on charger             |
| quiz answers identical to the DSP's     | —               | 25 / 32          | 24 / 32                |
