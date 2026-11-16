pragma circom 2.2.3;
template A$x() { signal input x; signal output y; signal z; y <== x; }
template A$y() { signal input x; signal output y; component c = A$x(); c.x <== x; y <== c.y * x; }
component main {public [x]} = A$y();
