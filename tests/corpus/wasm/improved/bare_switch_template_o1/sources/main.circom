pragma circom 2.0.0;
template M() { signal input a; signal output b; if (a == 0) b <-- a == 1 ? 1 : 2; else b <-- 0; }
component main = M();
