pragma circom 2.0.0;
template M() { signal input a; signal output b; var x[2] = [1, 2]; var y[2] = [3, 4]; var v[2][2] = [a == 0 ? x : y, x]; b <-- v[0][0]; }
component main = M();
