pragma circom 2.0.0;
template S(k) { signal input i; signal output o; var z; var w[2]; w[1] = k; z = w[1]; o <== i * z; }
template T() { signal input a; signal output c[2]; component s[2]; var t; for (var i = 0; i < 2; i++) { s[i] = S(i + 2); s[i].i <== a; c[i] <== s[i].o; } }
component main = T();
