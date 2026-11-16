pragma circom 2.2.3;
template $T$() { signal input x; signal output y; y <== x * 2; }
template U(n) { signal input x[2]; signal output y; component c = $T$(); c.x <== x[0]; y <== c.y * n[0]; }
component main = U([1,2]);
