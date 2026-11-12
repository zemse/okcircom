pragma circom 2.2.3;

include "square.circom";

template SumOfSquares() {
    signal input values[3];
    signal output total;
    component squares[3];
    for (var i = 0; i < 3; i++) {
        squares[i] = Square();
        squares[i].in <== values[i];
    }
    total <== squares[0].out + squares[1].out + squares[2].out;
}

component main = SumOfSquares();
